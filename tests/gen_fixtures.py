#!/usr/bin/env python3
"""Deterministic .sb3 fixture generator for the scratch2lua harness.

Usage:
    python tests/gen_fixtures.py
    python tests/gen_fixtures.py --out DIR --only motion_basics
    python tests/gen_fixtures.py --list

The generated .sb3 files are intentionally not checked in.  The aggregate
catalog written to tests/fixtures/manifest.json is checked in and describes
every scenario, the frames/seed the harness should use, and what it verifies.

Only the Python standard library is used.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import re
import struct
import zipfile
import zlib
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable, Iterable

ROOT = Path(__file__).resolve().parent
DEFAULT_OUT = ROOT / "fixtures" / "generated"
DEFAULT_MANIFEST = ROOT / "fixtures" / "manifest.json"
AGENT = "scratch2lua-fixtures"
VM_VERSION = "0.2.0"
PROJECT_VERSION = "3.0.0"


# ---------------------------------------------------------------------------
# Assets


def svg_bytes(color: str = "#ff0000", width: int = 8, height: int = 8) -> bytes:
    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" '
        f'viewBox="0 0 {width} {height}"><rect width="{width}" height="{height}" '
        f'fill="{color}"/></svg>'
    ).encode("utf-8")


def png_bytes(color: tuple[int, int, int, int] = (255, 0, 0, 255),
              width: int = 2, height: int = 2) -> bytes:
    raw = b"".join(b"\x00" + bytes(color) * width for _ in range(height))

    def chunk(kind: bytes, data: bytes) -> bytes:
        return (struct.pack(">I", len(data)) + kind + data +
                struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF))

    return (
        b"\x89PNG\r\n\x1a\n" +
        chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)) +
        chunk(b"IDAT", zlib.compress(raw, 9)) +
        chunk(b"IEND", b"")
    )


def wav_bytes(seconds: float, rate: int = 22050, channels: int = 1,
              bits: int = 16) -> tuple[bytes, int, int]:
    samples = max(1, int(round(seconds * rate)))
    if bits == 16:
        payload = b"\x00\x00" * samples * channels
    else:
        payload = b"\x80" * samples * channels
    block_align = channels * bits // 8
    header = (
        b"RIFF" + struct.pack("<I", 36 + len(payload)) + b"WAVE" +
        b"fmt " + struct.pack("<IHHIIHH", 16, 1, channels, rate,
                              rate * block_align, block_align, bits) +
        b"data" + struct.pack("<I", len(payload))
    )
    return header + payload, samples, rate


class AssetLibrary:
    def __init__(self) -> None:
        self.files: dict[str, bytes] = {}

    def add(self, data: bytes, ext: str) -> tuple[str, str]:
        digest = hashlib.md5(data).hexdigest()
        md5ext = f"{digest}.{ext}"
        self.files[md5ext] = data
        return digest, md5ext

    def costume(self, name: str, kind: str = "svg", color: str = "#ff0000",
                width: int = 8, height: int = 8,
                center: tuple[float, float] | None = None,
                bitmap_resolution: int = 1) -> dict[str, Any]:
        if kind == "png":
            data = png_bytes(width=width, height=height)
            data_format = "png"
        else:
            data = svg_bytes(color, width, height)
            data_format = "svg"
        asset_id, md5ext = self.add(data, data_format)
        cx, cy = center if center is not None else (width / 2, height / 2)
        return {
            "name": name,
            "bitmapResolution": bitmap_resolution,
            "dataFormat": data_format,
            "assetId": asset_id,
            "md5ext": md5ext,
            "rotationCenterX": cx,
            "rotationCenterY": cy,
            # Optional metadata from SPEC 3; the VM ignores it, the harness
            # uses it for the shared bounding-box approximation.
            "w": width,
            "h": height,
        }

    def sound(self, name: str, seconds: float = 0.1,
              rate: int = 22050) -> dict[str, Any]:
        data, samples, sample_rate = wav_bytes(seconds, rate=rate)
        asset_id, md5ext = self.add(data, "wav")
        return {
            "name": name,
            "assetId": asset_id,
            "dataFormat": "wav",
            "md5ext": md5ext,
            "rate": sample_rate,
            "sampleCount": samples,
        }


# ---------------------------------------------------------------------------
# Block model


class Block:
    """A Scratch block.  Inputs are Block/Lit/Ref/Stack values."""

    __slots__ = ("opcode", "inputs", "fields", "mutation")

    def __init__(self, opcode: str, inputs: dict[str, Any] | None = None,
                 fields: dict[str, Any] | None = None,
                 mutation: dict[str, Any] | None = None) -> None:
        self.opcode = opcode
        self.inputs = inputs or {}
        self.fields = fields or {}
        self.mutation = mutation


class Lit:
    __slots__ = ("value", "kind", "extra")

    def __init__(self, value: Any, kind: str = "number", extra: Any = None) -> None:
        self.value = value
        self.kind = kind
        self.extra = extra


class Ref:
    __slots__ = ("block", "boolean", "default_kind")

    def __init__(self, block: Block, boolean: bool = False,
                 default_kind: str = "number") -> None:
        self.block = block
        self.boolean = boolean
        self.default_kind = default_kind


class Stack:
    __slots__ = ("blocks",)

    def __init__(self, blocks: Iterable[Block]) -> None:
        self.blocks = list(blocks)


class Proto:
    """A shadow prototype block (used by procedures_definition)."""

    __slots__ = ("block",)

    def __init__(self, block: Block) -> None:
        self.block = block


def num(value: Any) -> Lit:
    return Lit(value, "number")


def text(value: Any) -> Lit:
    return Lit(value, "text")


def boolean(value: bool) -> Lit:
    return Lit("true" if value else "false", "boolean")


def color(value: str) -> Lit:
    return Lit(value, "color")


def broadcast_lit(name: str, broadcast_id: str) -> Lit:
    return Lit(name, "broadcast", extra=broadcast_id)


def rep(block: Block, default_kind: str = "number") -> Ref:
    return Ref(block, False, default_kind)


def bref(block: Block) -> Ref:
    return Ref(block, True, "boolean")


def stack(*blocks: Block) -> Stack:
    return Stack(blocks)


def _format_number(value: Any) -> str:
    if isinstance(value, bool):
        return "1" if value else "0"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float):
        if value.is_integer():
            return str(int(value))
        return repr(value)
    return str(value)


def slug(name: str) -> str:
    cleaned = re.sub(r"[^a-zA-Z0-9_]+", "_", name).strip("_").lower()
    return cleaned or "x"


class BlockBuilder:
    def __init__(self, target: "Target") -> None:
        self.target = target
        self.blocks: dict[str, dict[str, Any]] = {}
        self._next_id = 1
        self._seen: set[Block] = set()
        self._x = 0
        self._y = 0

    def _new_id(self) -> str:
        block_id = f"b{self._next_id}"
        self._next_id += 1
        return block_id

    def add_script(self, hat: Block, body: Iterable[Block] = (),
                   x: int | None = None, y: int | None = None) -> str:
        if x is None:
            x = self._x
            self._y += 240
        if y is None:
            y = self._y
        hat_id = self._emit(hat, parent=None, top_level=True, x=x, y=y)
        self._chain(list(body), hat_id)
        return hat_id

    def _emit(self, block: Block, parent: str | None,
              top_level: bool = False, shadow: bool = False,
              x: int = 0, y: int = 0) -> str:
        if block in self._seen:
            raise ValueError(f"block reused in target {self.target.name}: {block.opcode}")
        self._seen.add(block)
        block_id = self._new_id()
        obj: dict[str, Any] = {
            "opcode": block.opcode,
            "next": None,
            "parent": parent,
            "inputs": {},
            "fields": {},
            "shadow": shadow,
            "topLevel": top_level,
        }
        if top_level:
            obj["x"] = x
            obj["y"] = y
        self.blocks[block_id] = obj
        for key, value in block.inputs.items():
            serialized = self._input(value, block_id)
            if serialized is not None:
                obj["inputs"][key] = serialized
        for key, value in block.fields.items():
            obj["fields"][key] = value
        if block.mutation:
            obj["mutation"] = block.mutation
        return block_id

    def _chain(self, blocks: list[Block], parent: str | None,
               link_parent: bool = True) -> str | None:
        first = None
        previous = parent
        for index, block in enumerate(blocks):
            block_id = self._emit(block, parent=previous)
            if first is None:
                first = block_id
            if previous is not None and (index > 0 or link_parent):
                self.blocks[previous]["next"] = block_id
            previous = block_id
        return first

    def _input(self, value: Any, parent: str) -> Any:
        if value is None:
            return None
        if isinstance(value, Stack):
            if not value.blocks:
                return None
            first = self._chain(value.blocks, parent, link_parent=False)
            return [2, first]
        if isinstance(value, Proto):
            block_id = self._emit(value.block, parent=parent, shadow=True)
            return [1, block_id]
        if isinstance(value, Block):
            value = Ref(value)
        if isinstance(value, Ref):
            block_id = self._emit(value.block, parent=parent)
            if value.boolean:
                return [2, block_id]
            default = [4, "0"] if value.default_kind == "number" else [10, ""]
            return [3, block_id, default]
        if isinstance(value, Lit):
            if value.kind == "number":
                return [1, [4, _format_number(value.value)]]
            if value.kind == "boolean":
                return [1, [10, str(value.value)]]
            if value.kind == "color":
                return [1, [9, str(value.value)]]
            if value.kind == "broadcast":
                return [1, [11, str(value.value), value.extra]]
            return [1, [10, str(value.value)]]
        raise TypeError(f"unsupported input value {value!r}")


# ---------------------------------------------------------------------------
# Targets and project


@dataclass
class Variable:
    id: str
    name: str
    value: Any
    kind: str = "scalar"


class Target:
    def __init__(self, project: "Project", name: str, is_stage: bool = False) -> None:
        self.project = project
        self.name = name
        self.is_stage = is_stage
        self.costumes: list[dict[str, Any]] = []
        self.sounds: list[dict[str, Any]] = []
        self.variables: dict[str, Variable] = {}
        self.lists: dict[str, Variable] = {}
        self.blocks = BlockBuilder(self)
        self.x = 0
        self.y = 0
        self.size = 100
        self.direction = 90
        self.visible = True
        self.draggable = False
        self.rotation_style = "all around"
        self.volume = 100
        self.current_costume = 0

    def add_variable(self, name: str, value: Any = 0) -> str:
        prefix = "global" if self.is_stage else f"local_{slug(self.name)}"
        var_id = f"{prefix}_{slug(name)}"
        while var_id in self.variables or var_id in self.lists:
            var_id += "_x"
        self.variables[var_id] = Variable(var_id, name, value, "scalar")
        return var_id

    def add_list(self, name: str, value: Iterable[Any] = ()) -> str:
        prefix = "global" if self.is_stage else f"local_{slug(self.name)}"
        list_id = f"{prefix}_list_{slug(name)}"
        while list_id in self.variables or list_id in self.lists:
            list_id += "_x"
        self.lists[list_id] = Variable(list_id, name, list(value), "list")
        return list_id

    def var_field(self, name: str) -> list[Any]:
        for variable in self.variables.values():
            if variable.name == name:
                return [name, variable.id]
        raise KeyError(f"{self.name} has no variable {name!r}")

    def list_field(self, name: str) -> list[Any]:
        for variable in self.lists.values():
            if variable.name == name:
                return [name, variable.id]
        raise KeyError(f"{self.name} has no list {name!r}")

    def to_json(self, layer_order: int) -> dict[str, Any]:
        variables = {var.id: [var.name, var.value] for var in self.variables.values()}
        lists = {var.id: [var.name, list(var.value)] for var in self.lists.values()}
        obj: dict[str, Any] = {
            "isStage": self.is_stage,
            "name": self.name,
            "variables": variables,
            "lists": lists,
            "broadcasts": dict(self.project.broadcasts) if self.is_stage else {},
            "blocks": self.blocks.blocks,
            "comments": {},
            "currentCostume": self.current_costume,
            "costumes": self.costumes,
            "sounds": self.sounds,
            "volume": self.volume,
            "layerOrder": layer_order,
        }
        if self.is_stage:
            obj.update({
                "tempo": 60,
                "videoTransparency": 50,
                "videoState": "off",
                "textToSpeechLanguage": None,
            })
        else:
            obj.update({
                "visible": self.visible,
                "x": self.x,
                "y": self.y,
                "size": self.size,
                "direction": self.direction,
                "draggable": self.draggable,
                "rotationStyle": self.rotation_style,
            })
        return obj


class Project:
    def __init__(self, name: str) -> None:
        self.name = name
        self.assets = AssetLibrary()
        self.stage = Target(self, "Stage", True)
        self.stage.costumes.append(self.assets.costume("backdrop1", "svg", "#ffffff"))
        self.sprites: list[Target] = []
        self.broadcasts: dict[str, str] = {}
        self._broadcast_ids: dict[str, str] = {}

    def sprite(self, name: str, *, x: float = 0, y: float = 0,
               size: float = 100, direction: float = 90,
               costumes: int = 1, sounds: int = 0) -> Target:
        target = Target(self, name, False)
        palette = ["#ff0000", "#00aa00", "#0000ff", "#ffaa00", "#aa00aa"]
        for index in range(max(1, costumes)):
            target.costumes.append(self.assets.costume(
                f"costume{index + 1}", "svg", palette[index % len(palette)],
                width=8 + index * 4, height=8 + index * 4))
        for index in range(sounds):
            target.sounds.append(self.assets.sound(f"sound{index + 1}", 0.1))
        target.x = x
        target.y = y
        target.size = size
        target.direction = direction
        self.sprites.append(target)
        return target

    def broadcast(self, name: str) -> tuple[str, str]:
        key = name.lower()
        if key not in self._broadcast_ids:
            broadcast_id = f"broadcast_{slug(name)}"
            while broadcast_id in self._broadcast_ids.values():
                broadcast_id += "_x"
            self._broadcast_ids[key] = broadcast_id
            self.broadcasts[broadcast_id] = name
        return name, self._broadcast_ids[key]

    def var_field(self, target: Target, name: str, global_: bool = False) -> list[Any]:
        owner = self.stage if global_ else target
        return owner.var_field(name)

    def list_field(self, target: Target, name: str, global_: bool = False) -> list[Any]:
        owner = self.stage if global_ else target
        return owner.list_field(name)

    def to_json(self) -> dict[str, Any]:
        targets = [self.stage.to_json(0)]
        for index, sprite in enumerate(self.sprites, start=1):
            targets.append(sprite.to_json(index))
        opcodes = {
            block["opcode"]
            for target in [self.stage] + self.sprites
            for block in target.blocks.blocks.values()
        }
        extensions = []
        if any(opcode.startswith("pen_") for opcode in opcodes):
            extensions.append("pen")
        return {
            "targets": targets,
            "monitors": [],
            "extensions": extensions,
            "meta": {
                "semver": PROJECT_VERSION,
                "vm": VM_VERSION,
                "agent": AGENT,
            },
        }


# ---------------------------------------------------------------------------
# Common block helpers


def hat_flag() -> Block:
    return Block("event_whenflagclicked")


def hat_clone() -> Block:
    return Block("control_start_as_clone")


def hat_key(key: str) -> Block:
    return Block("event_whenkeypressed", fields={"KEY_OPTION": [key, None]})


def hat_broadcast(project: Project, name: str) -> Block:
    bname, bid = project.broadcast(name)
    return Block("event_whenbroadcastreceived",
                 fields={"BROADCAST_OPTION": [bname, bid]})


def hat_backdrop(name: str) -> Block:
    return Block("event_whenbackdropswitchesto", fields={"BACKDROP": [name, None]})


def hat_timer(seconds: float) -> Block:
    return Block("event_whengreaterthan",
                 inputs={"VALUE": num(seconds)},
                 fields={"WHENGREATERTHANMENU": ["TIMER", None]})


def set_var(project: Project, target: Target, name: str, value: Any,
            global_: bool = False) -> Block:
    return Block("data_setvariableto", {"VALUE": value},
                 {"VARIABLE": project.var_field(target, name, global_)})


def change_var(project: Project, target: Target, name: str, value: Any,
               global_: bool = False) -> Block:
    return Block("data_changevariableby", {"VALUE": value},
                 {"VARIABLE": project.var_field(target, name, global_)})


def get_var(project: Project, target: Target, name: str,
            global_: bool = False) -> Block:
    return Block("data_variable", {},
                 {"VARIABLE": project.var_field(target, name, global_)})


def list_add(project: Project, target: Target, name: str, value: Any,
             global_: bool = False) -> Block:
    return Block("data_addtolist", {"ITEM": value},
                 {"LIST": project.list_field(target, name, global_)})


def list_delete(project: Project, target: Target, name: str, index: Any,
                global_: bool = False) -> Block:
    return Block("data_deleteoflist", {"INDEX": index},
                 {"LIST": project.list_field(target, name, global_)})


def list_delete_all(project: Project, target: Target, name: str,
                    global_: bool = False) -> Block:
    return Block("data_deletealloflist", {},
                 {"LIST": project.list_field(target, name, global_)})


def list_insert(project: Project, target: Target, name: str, index: Any,
                value: Any, global_: bool = False) -> Block:
    return Block("data_insertatlist", {"INDEX": index, "ITEM": value},
                 {"LIST": project.list_field(target, name, global_)})


def list_replace(project: Project, target: Target, name: str, index: Any,
                 value: Any, global_: bool = False) -> Block:
    return Block("data_replaceitemoflist", {"INDEX": index, "ITEM": value},
                 {"LIST": project.list_field(target, name, global_)})


def list_item(project: Project, target: Target, name: str, index: Any,
              global_: bool = False) -> Block:
    return Block("data_itemoflist", {"INDEX": index},
                 {"LIST": project.list_field(target, name, global_)})


def list_index_of(project: Project, target: Target, name: str, value: Any,
                  global_: bool = False) -> Block:
    return Block("data_itemnumoflist", {"ITEM": value},
                 {"LIST": project.list_field(target, name, global_)})


def list_length(project: Project, target: Target, name: str,
                global_: bool = False) -> Block:
    return Block("data_lengthoflist", {},
                 {"LIST": project.list_field(target, name, global_)})


def list_contains(project: Project, target: Target, name: str, value: Any,
                  global_: bool = False) -> Block:
    return Block("data_listcontainsitem", {"ITEM": value},
                 {"LIST": project.list_field(target, name, global_)})


def list_contents(project: Project, target: Target, name: str,
                  global_: bool = False) -> Block:
    return Block("data_listcontents", {},
                 {"LIST": project.list_field(target, name, global_)})


def op_add(a: Any, b: Any) -> Block:
    return Block("operator_add", {"NUM1": a, "NUM2": b})


def op_sub(a: Any, b: Any) -> Block:
    return Block("operator_subtract", {"NUM1": a, "NUM2": b})


def op_mul(a: Any, b: Any) -> Block:
    return Block("operator_multiply", {"NUM1": a, "NUM2": b})


def op_div(a: Any, b: Any) -> Block:
    return Block("operator_divide", {"NUM1": a, "NUM2": b})


def op_mod(a: Any, b: Any) -> Block:
    return Block("operator_mod", {"NUM1": a, "NUM2": b})


def op_round(a: Any) -> Block:
    return Block("operator_round", {"NUM": a})


def op_random(a: Any, b: Any) -> Block:
    return Block("operator_random", {"FROM": a, "TO": b})


def op_lt(a: Any, b: Any) -> Block:
    return Block("operator_lt", {"OPERAND1": a, "OPERAND2": b})


def op_gt(a: Any, b: Any) -> Block:
    return Block("operator_gt", {"OPERAND1": a, "OPERAND2": b})


def op_eq(a: Any, b: Any) -> Block:
    return Block("operator_equals", {"OPERAND1": a, "OPERAND2": b})


def op_and(a: Any, b: Any) -> Block:
    return Block("operator_and", {"OPERAND1": a, "OPERAND2": b})


def op_or(a: Any, b: Any) -> Block:
    return Block("operator_or", {"OPERAND1": a, "OPERAND2": b})


def op_not(a: Any) -> Block:
    return Block("operator_not", {"OPERAND": a})


def op_join(a: Any, b: Any) -> Block:
    return Block("operator_join", {"STRING1": a, "STRING2": b})


def op_letter(index: Any, value: Any) -> Block:
    return Block("operator_letter_of", {"LETTER": index, "STRING": value})


def op_length(value: Any) -> Block:
    return Block("operator_length", {"STRING": value})


def op_contains(value: Any, needle: Any) -> Block:
    return Block("operator_contains", {"STRING1": value, "STRING2": needle})


def op_mathop(operator: str, value: Any) -> Block:
    return Block("operator_mathop", {"NUM": value}, {"OPERATOR": [operator, None]})


def get_x() -> Block:
    return Block("motion_xposition")


def get_y() -> Block:
    return Block("motion_yposition")


def get_direction() -> Block:
    return Block("motion_direction")


def get_size() -> Block:
    return Block("looks_size")


def get_costume_number() -> Block:
    return Block("looks_costumenumbername", fields={"NUMBER_NAME": ["number", None]})


def get_costume_name() -> Block:
    return Block("looks_costumenumbername", fields={"NUMBER_NAME": ["name", None]})


def get_backdrop_number() -> Block:
    return Block("looks_backdropnumbername", fields={"NUMBER_NAME": ["number", None]})


def get_backdrop_name() -> Block:
    return Block("looks_backdropnumbername", fields={"NUMBER_NAME": ["name", None]})


def get_timer() -> Block:
    return Block("sensing_timer")


def get_mouse_x() -> Block:
    return Block("sensing_mousex")


def get_mouse_y() -> Block:
    return Block("sensing_mousey")


def get_mouse_down() -> Block:
    return Block("sensing_mousedown")


def get_key_pressed(key: str) -> Block:
    return Block("sensing_keypressed", inputs={"KEY_OPTION": text(key)})


def of_block(prop: str, obj: Any) -> Block:
    return Block("sensing_of", {"OBJECT": obj}, {"PROPERTY": [prop, None]})


def if_block(cond: Any, body: Iterable[Block],
             else_body: Iterable[Block] | None = None) -> Block:
    inputs: dict[str, Any] = {"CONDITION": bref(cond) if isinstance(cond, Block) else cond,
                              "SUBSTACK": Stack(body)}
    if else_body is not None:
        inputs["SUBSTACK2"] = Stack(else_body)
    return Block("control_if_else" if else_body is not None else "control_if", inputs)


def repeat(times: Any, body: Iterable[Block]) -> Block:
    return Block("control_repeat", {"TIMES": times, "SUBSTACK": Stack(body)})


def forever(body: Iterable[Block]) -> Block:
    return Block("control_forever", {"SUBSTACK": Stack(body)})


def repeat_until(cond: Any, body: Iterable[Block]) -> Block:
    return Block("control_repeat_until",
                 {"CONDITION": bref(cond) if isinstance(cond, Block) else cond,
                  "SUBSTACK": Stack(body)})


def wait_until(cond: Any) -> Block:
    return Block("control_wait_until",
                 {"CONDITION": bref(cond) if isinstance(cond, Block) else cond})


def while_(cond: Any, body: Iterable[Block]) -> Block:
    return Block("control_while",
                 {"CONDITION": bref(cond) if isinstance(cond, Block) else cond,
                  "SUBSTACK": Stack(body)})


def wait(seconds: Any) -> Block:
    return Block("control_wait", {"DURATION": seconds})


def stop(option: str) -> Block:
    has_next = "true" if option.startswith("other scripts") else "false"
    return Block("control_stop", {},
                 {"STOP_OPTION": [option, None]},
                 {"tagName": "mutation", "children": [], "hasnext": has_next})


def create_clone(target_name: str = "_myself_") -> Block:
    return Block("control_create_clone_of", {"CLONE_OPTION": text(target_name)})


def delete_clone() -> Block:
    return Block("control_delete_this_clone")


def broadcast(project: Project, name: str) -> Block:
    bname, bid = project.broadcast(name)
    return Block("event_broadcast",
                 {"BROADCAST_INPUT": broadcast_lit(bname, bid)})


def broadcast_wait(project: Project, name: str) -> Block:
    bname, bid = project.broadcast(name)
    return Block("event_broadcastandwait",
                 {"BROADCAST_INPUT": broadcast_lit(bname, bid)})


# ---------------------------------------------------------------------------
# Custom blocks


@dataclass
class Procedure:
    key: str
    proccode: str
    params: list[tuple[str, str, str]]
    argument_ids: list[str]
    warp: bool

    def call(self, *values: Any) -> Block:
        inputs = {}
        for arg_id, value in zip(self.argument_ids, values):
            inputs[arg_id] = value
        mutation = {
            "tagName": "mutation",
            "children": [],
            "proccode": self.proccode,
            "argumentids": json.dumps(self.argument_ids),
            "warp": "true" if self.warp else "false",
        }
        return Block("procedures_call", inputs, {}, mutation)

    def arg(self, name: str, kind: str = "number") -> Block:
        for param_name, param_type, _default in self.params:
            if param_name == name:
                if param_type == "boolean":
                    return Block("argument_reporter_boolean", {}, {"VALUE": [name, None]})
                return Block("argument_reporter_string_number", {}, {"VALUE": [name, None]})
        raise KeyError(name)


def define_procedure(project: Project, target: Target, key: str,
                     proccode: str,
                     params: list[tuple[str, str, str]],
                     body: Callable[[Procedure], Iterable[Block]],
                     warp: bool = False) -> Procedure:
    argument_ids = [f"arg_{slug(key)}_{index}" for index in range(len(params))]
    prototype = Block("procedures_prototype", {}, {}, {
        "tagName": "mutation",
        "children": [],
        "proccode": proccode,
        "argumentids": json.dumps(argument_ids),
        "argumentnames": json.dumps([param[0] for param in params]),
        "argumentdefaults": json.dumps([param[2] for param in params]),
        "argumenttypes": json.dumps([param[1] for param in params]),
        "warp": "true" if warp else "false",
    })
    definition = Block("procedures_definition", {"custom_block": Proto(prototype)})
    procedure = Procedure(key, proccode, params, argument_ids, warp)
    target.blocks.add_script(definition, body(procedure))
    return procedure


# ---------------------------------------------------------------------------
# Scenarios


@dataclass
class Scenario:
    name: str
    description: str
    verifies: list[str]
    frames: int
    seed: int
    build: Callable[[Project], None]
    inputs: dict[str, Any] | None = None


SCENARIOS: list[Scenario] = []


def scenario(name: str, *, description: str, verifies: Iterable[str],
             frames: int = 8, seed: int = 12345,
             inputs: dict[str, Any] | None = None) -> Callable:
    def decorate(function: Callable[[Project], None]) -> Callable[[Project], None]:
        SCENARIOS.append(Scenario(name, description, list(verifies), frames,
                                  seed, function, inputs))
        return function
    return decorate


def _script(target: Target, hat: Block, body: Iterable[Block],
            x: int | None = None, y: int | None = None) -> None:
    target.blocks.add_script(hat, list(body), x, y)


# -- motion -----------------------------------------------------------------


@scenario("motion_basics", frames=4,
          description="Core motion setters, relative moves and reporters",
          verifies=["motion_gotoxy", "motion_movesteps", "motion_turnright",
                    "motion_turnleft", "motion_pointindirection",
                    "motion_changexby", "motion_changeyby", "motion_setx",
                    "motion_sety", "motion_setrotationstyle",
                    "motion_xposition", "motion_yposition", "motion_direction"])
def motion_basics(p: Project) -> None:
    s = p.sprite("Sprite1")
    for name in ("rx", "ry", "rdir"):
        s.add_variable(name, 0)
    _script(s, hat_flag(), [
        Block("motion_gotoxy", {"X": num(10), "Y": num(-20)}),
        Block("motion_movesteps", {"STEPS": num(10)}),
        Block("motion_turnright", {"DEGREES": num(15)}),
        Block("motion_turnleft", {"DEGREES": num(5)}),
        Block("motion_pointindirection", {"DIRECTION": num(45)}),
        Block("motion_changexby", {"DX": num(5)}),
        Block("motion_changeyby", {"DY": num(-3)}),
        Block("motion_setx", {"X": num(20)}),
        Block("motion_sety", {"Y": num(10)}),
        Block("motion_setrotationstyle", fields={"STYLE": ["left-right", None]}),
        set_var(p, s, "rx", get_x()),
        set_var(p, s, "ry", get_y()),
        set_var(p, s, "rdir", get_direction()),
    ])


@scenario("motion_goto_glide", frames=12,
          description="Go to sprite, point towards and glide timing",
          verifies=["motion_goto", "motion_pointtowards", "motion_glidesecstoxy",
                    "motion_glideto", "motion_direction"])
def motion_goto_glide(p: Project) -> None:
    a = p.sprite("A")
    b = p.sprite("B", x=100, y=50)
    for target in (a, b):
        target.add_variable("dir", 0)
        target.add_variable("gx", 0)
        target.add_variable("gy", 0)
    _script(a, hat_flag(), [
        Block("motion_gotoxy", {"X": num(10), "Y": num(20)}),
        Block("motion_goto", {"TO": text("B")}),
        Block("motion_pointtowards", {"TOWARDS": text("B")}),
        set_var(p, a, "dir", get_direction()),
        Block("motion_glidesecstoxy", {"SECS": num(0.1), "X": num(-30), "Y": num(40)}),
        set_var(p, a, "gx", get_x()),
        set_var(p, a, "gy", get_y()),
        Block("motion_glideto", {"SECS": num(0.1), "TO": text("B")}),
        set_var(p, a, "gx", get_x()),
        set_var(p, a, "gy", get_y()),
    ])
    _script(b, hat_flag(), [
        Block("motion_gotoxy", {"X": num(100), "Y": num(50)}),
    ])


@scenario("motion_edge_bounce", frames=4,
          description="Bounding-box edge bounce keeps the sprite on stage",
          verifies=["motion_ifonedgebounce", "motion_movesteps", "motion_gotoxy",
                    "motion_xposition", "motion_yposition", "motion_direction"])
def motion_edge_bounce(p: Project) -> None:
    s = p.sprite("Sprite1", costumes=1)
    for name in ("rx", "ry", "rdir"):
        s.add_variable(name, 0)
    _script(s, hat_flag(), [
        Block("motion_gotoxy", {"X": num(235), "Y": num(0)}),
        Block("motion_pointindirection", {"DIRECTION": num(90)}),
        Block("motion_movesteps", {"STEPS": num(20)}),
        Block("motion_ifonedgebounce"),
        set_var(p, s, "rx", get_x()),
        set_var(p, s, "ry", get_y()),
        set_var(p, s, "rdir", get_direction()),
    ])


# -- looks ------------------------------------------------------------------


@scenario("looks_basics", frames=10,
          description="Costumes, size, effects, visibility and say/think bubbles",
          verifies=["looks_show", "looks_hide", "looks_setsizeto",
                    "looks_changesizeby", "looks_seteffectto",
                    "looks_changeeffectby", "looks_switchcostumeto",
                    "looks_nextcostume", "looks_costumenumbername", "looks_size",
                    "looks_say", "looks_think", "looks_sayforsecs",
                    "looks_thinkforsecs"])
def looks_basics(p: Project) -> None:
    s = p.sprite("Sprite1", costumes=3)
    for name in ("cnum", "cname", "sz"):
        s.add_variable(name, 0)
    _script(s, hat_flag(), [
        Block("looks_hide"),
        Block("looks_show"),
        Block("looks_setsizeto", {"SIZE": num(150)}),
        Block("looks_changesizeby", {"CHANGE": num(-25)}),
        set_var(p, s, "sz", get_size()),
        Block("looks_seteffectto", {"VALUE": num(25)},
               {"EFFECT": ["color", None]}),
        Block("looks_changeeffectby", {"CHANGE": num(10)},
               {"EFFECT": ["ghost", None]}),
        Block("looks_switchcostumeto", {"COSTUME": text("costume2")}),
        Block("looks_nextcostume"),
        set_var(p, s, "cnum", get_costume_number()),
        set_var(p, s, "cname", get_costume_name()),
        Block("looks_say", {"MESSAGE": text("hello")}),
        Block("looks_think", {"MESSAGE": text("hmm")}),
        Block("looks_sayforsecs", {"MESSAGE": text("bye"), "SECS": num(0.1)}),
        Block("looks_thinkforsecs", {"MESSAGE": text("..."), "SECS": num(0.1)}),
    ])


@scenario("looks_png_costume", frames=3,
          description="PNG costume asset, name switch and size",
          verifies=["looks_switchcostumeto", "looks_costumenumbername",
                    "looks_setsizeto", "png asset"])
def looks_png_costume(p: Project) -> None:
    s = p.sprite("Sprite1")
    s.costumes = [p.assets.costume("pngcostume", "png", width=4, height=4)]
    for name in ("cnum", "cname"):
        s.add_variable(name, 0)
    _script(s, hat_flag(), [
        Block("looks_switchcostumeto", {"COSTUME": text("pngcostume")}),
        set_var(p, s, "cnum", get_costume_number()),
        set_var(p, s, "cname", get_costume_name()),
        Block("looks_setsizeto", {"SIZE": num(200)}),
    ])


@scenario("looks_backdrop", frames=8,
          description="Backdrop switching, backdrop reporters and the backdrop hat",
          verifies=["looks_switchbackdropto", "looks_nextbackdrop",
                    "looks_switchbackdroptoandwait", "looks_backdropnumbername",
                    "event_whenbackdropswitchesto"])
def looks_backdrop(p: Project) -> None:
    s = p.sprite("Sprite1")
    p.stage.costumes.extend([
        p.assets.costume("backdrop2", "svg", "#00ff00"),
        p.assets.costume("backdrop3", "svg", "#0000ff"),
    ])
    p.stage.add_variable("backdrop_hat", 0)
    s.add_variable("bdnum", 0)
    s.add_variable("bdname", 0)
    s.add_variable("bdnum2", 0)
    _script(p.stage, hat_backdrop("backdrop3"), [
        set_var(p, p.stage, "backdrop_hat", num(1)),
    ])
    _script(s, hat_flag(), [
        Block("looks_switchbackdropto", {"BACKDROP": text("backdrop2")}),
        set_var(p, s, "bdnum", get_backdrop_number()),
        set_var(p, s, "bdname", get_backdrop_name()),
        Block("looks_nextbackdrop"),
        Block("looks_switchbackdropto", {"BACKDROP": text("backdrop1")}),
        Block("looks_switchbackdroptoandwait", {"BACKDROP": text("backdrop3")}),
        set_var(p, s, "bdnum2", get_backdrop_number()),
    ])


# -- sound ------------------------------------------------------------------


@scenario("sound_timing", frames=18,
          description="Sound volume, effects and play-until-done timing",
          verifies=["sound_setvolumeto", "sound_changevolumeby", "sound_volume",
                    "sound_play", "sound_playuntildone", "sound_stopallsounds",
                    "sound_seteffectto", "sound_cleareffects", "sensing_timer"])
def sound_timing(p: Project) -> None:
    s = p.sprite("Sprite1", sounds=2)
    # Replace the default 0.1s sounds with 0.1s and 0.2s clips.
    s.sounds = [
        p.assets.sound("beep", 0.1),
        p.assets.sound("long", 0.2),
    ]
    for name in ("vol", "after_play", "after_wait1", "after_wait2"):
        s.add_variable(name, 0)
    _script(s, hat_flag(), [
        Block("sound_setvolumeto", {"VOLUME": num(80)}),
        Block("sound_changevolumeby", {"VOLUME": num(-10)}),
        set_var(p, s, "vol", Block("sound_volume")),
        Block("sound_play", {"SOUND_MENU": text("beep")}),
        set_var(p, s, "after_play", get_timer()),
        Block("sound_playuntildone", {"SOUND_MENU": text("beep")}),
        set_var(p, s, "after_wait1", get_timer()),
        Block("sound_playuntildone", {"SOUND_MENU": text("long")}),
        set_var(p, s, "after_wait2", get_timer()),
        Block("sound_seteffectto", {"VALUE": num(10)},
               {"EFFECT": ["pitch", None]}),
        Block("sound_cleareffects"),
        Block("sound_stopallsounds"),
    ])


# -- events -----------------------------------------------------------------


@scenario("events_keys", frames=10,
          description="Key hats, stage-click hat and scripted input injection",
          verifies=["event_whenkeypressed", "event_whenstageclicked",
                    "event_whenflagclicked"],
          inputs={
              "keys": [
                  {"frame": 2, "key": "space", "down": True},
                  {"frame": 3, "key": "space", "down": False},
                  {"frame": 4, "key": "a", "down": True},
                  {"frame": 5, "key": "a", "down": False},
              ],
              "clicks": [{"frame": 6, "x": 200, "y": 150}],
          })
def events_keys(p: Project) -> None:
    s = p.sprite("Sprite1")
    p.stage.add_variable("stage_clicks", 0)
    for name in ("space_count", "a_count", "phase"):
        s.add_variable(name, 0)
    _script(s, hat_flag(), [set_var(p, s, "phase", num(0))])
    _script(s, hat_key("space"), [
        change_var(p, s, "space_count", num(1)),
        set_var(p, s, "phase", num(1)),
    ])
    _script(s, hat_key("a"), [change_var(p, s, "a_count", num(1))])
    _script(p.stage, Block("event_whenstageclicked"), [
        change_var(p, p.stage, "stage_clicks", num(1)),
    ])


@scenario("events_broadcast", frames=8,
          description="Broadcast ordering, broadcast-and-wait, and case folding",
          verifies=["event_broadcast", "event_broadcastandwait",
                    "event_whenbroadcastreceived"],
          inputs={})
def events_broadcast(p: Project) -> None:
    a = p.sprite("A")
    b = p.sprite("B")
    c = p.sprite("C")
    p.stage.add_list("log", [])
    _script(a, hat_flag(), [
        list_add(p, p.stage, "log", text("start"), global_=True),
        broadcast(p, "Go"),
        list_add(p, p.stage, "log", text("after-go"), global_=True),
        broadcast_wait(p, "done"),
        list_add(p, p.stage, "log", text("after-wait"), global_=True),
    ])
    _script(b, hat_broadcast(p, "go"), [
        list_add(p, p.stage, "log", text("go-recv"), global_=True),
        broadcast(p, "DONE"),
    ])
    _script(c, hat_broadcast(p, "done"), [
        list_add(p, p.stage, "log", text("done-recv"), global_=True),
    ])


# -- clones -----------------------------------------------------------------


@scenario("clones_basic", frames=8,
          description="Create clones of myself; clone hats and local state",
          verifies=["control_create_clone_of", "control_start_as_clone",
                    "motion_setx", "motion_sety", "data_changevariableby"])
def clones_basic(p: Project) -> None:
    s = p.sprite("Sprite1")
    s.add_variable("clone_counter", 0)
    p.stage.add_variable("clones_seen", 0)
    _script(s, hat_flag(), [
        repeat(num(3), [create_clone()]),
    ])
    _script(s, hat_clone(), [
        change_var(p, s, "clone_counter", num(1)),
        change_var(p, p.stage, "clones_seen", num(1), global_=True),
        Block("motion_setx", {"X": rep(op_mul(get_var(p, s, "clone_counter"), num(20)))}),
        Block("motion_sety", {"Y": rep(op_mul(get_var(p, s, "clone_counter"), num(10)))}),
    ])


@scenario("clones_of_other", frames=8,
          description="Clone another sprite; clone hats run on the other sprite",
          verifies=["control_create_clone_of", "control_start_as_clone",
                    "motion_setx", "data_changevariableby"])
def clones_of_other(p: Project) -> None:
    a = p.sprite("A")
    b = p.sprite("B", x=50, y=50)
    b.add_variable("clone_id", 0)
    p.stage.add_variable("b_clones", 0)
    _script(a, hat_flag(), [
        repeat(num(2), [create_clone("B")]),
    ])
    _script(b, hat_clone(), [
        change_var(p, b, "clone_id", num(1)),
        change_var(p, p.stage, "b_clones", num(1), global_=True),
        Block("motion_setx", {"X": rep(op_add(num(60), get_var(p, b, "clone_id")))}),
    ])


# -- control ----------------------------------------------------------------


@scenario("control_loops", frames=24,
          description="Repeat, repeat-until, wait-until, while and forever loops",
          verifies=["control_repeat", "control_repeat_until", "control_wait_until",
                    "control_while", "control_forever", "control_wait",
                    "operator_lt", "operator_gt"])
def control_loops(p: Project) -> None:
    s = p.sprite("Sprite1")
    s.add_variable("i", 0)
    s.add_variable("while_count", 0)
    s.add_variable("forever_count", 0)
    p.stage.add_list("log", [])
    _script(s, hat_flag(), [
        repeat(num(3), [
            change_var(p, s, "i", num(1)),
            list_add(p, p.stage, "log", get_var(p, s, "i"), global_=True),
        ]),
        repeat_until(op_gt(get_var(p, s, "i"), num(5)), [
            change_var(p, s, "i", num(1)),
        ]),
        wait_until(op_gt(get_timer(), num(0.1))),
        set_var(p, s, "i", num(8)),
        while_(op_gt(get_var(p, s, "i"), num(0)), [
            change_var(p, s, "i", num(-2)),
            change_var(p, s, "while_count", num(1)),
        ]),
    ])
    _script(s, hat_flag(), [
        forever([
            change_var(p, s, "forever_count", num(1)),
            wait(num(0.1)),
        ]),
    ])


@scenario("control_stop_this", frames=8,
          description="Stop this script leaves sibling scripts running",
          verifies=["control_stop", "control_repeat", "operator_equals"])
def control_stop_this(p: Project) -> None:
    s = p.sprite("Sprite1")
    for name in ("v", "other"):
        s.add_variable(name, 0)
    _script(s, hat_flag(), [
        repeat(num(5), [
            change_var(p, s, "v", num(1)),
            if_block(op_eq(get_var(p, s, "v"), num(2)), [stop("this script")]),
        ]),
        set_var(p, s, "v", num(99)),
    ])
    _script(s, hat_flag(), [
        forever([change_var(p, s, "other", num(1))]),
    ])


@scenario("control_stop_other", frames=10,
          description="Stop other scripts in the sprite",
          verifies=["control_stop", "control_wait", "control_forever"])
def control_stop_other(p: Project) -> None:
    s = p.sprite("Sprite1")
    for name in ("v", "other"):
        s.add_variable(name, 0)
    _script(s, hat_flag(), [
        set_var(p, s, "v", num(1)),
        wait(num(0.05)),
        stop("other scripts in sprite"),
        set_var(p, s, "v", num(3)),
    ])
    _script(s, hat_flag(), [
        wait(num(0.1)),
        forever([change_var(p, s, "other", num(1))]),
    ])


@scenario("control_stop_all", frames=10,
          description="Stop all stops sibling sprites and removes clones",
          verifies=["control_stop", "control_wait", "control_create_clone_of"])
def control_stop_all(p: Project) -> None:
    a = p.sprite("A")
    b = p.sprite("B")
    a.add_variable("v", 0)
    b.add_variable("other", 0)
    _script(a, hat_flag(), [
        create_clone(),
        wait(num(0.05)),
        set_var(p, a, "v", num(1)),
        stop("all"),
    ])
    _script(b, hat_flag(), [
        wait(num(0.1)),
        forever([change_var(p, b, "other", num(1))]),
    ])


# -- custom blocks ----------------------------------------------------------


@scenario("custom_block_args", frames=4,
          description="Custom block numeric and boolean parameters",
          verifies=["procedures_definition", "procedures_call",
                    "argument_reporter_string_number",
                    "argument_reporter_boolean", "control_if_else"])
def custom_block_args(p: Project) -> None:
    s = p.sprite("Sprite1")
    for name in ("result", "shouted"):
        s.add_variable(name, 0)
    jump = define_procedure(
        p, s, "jump", "jump %s steps",
        [("height", "number", "")],
        lambda proc: [
            change_var(p, s, "result", proc.arg("height")),
            Block("motion_changeyby", {"DY": proc.arg("height")}),
        ])
    shout = define_procedure(
        p, s, "shout", "shout %s if %b",
        [("word", "number", ""), ("loud", "boolean", "false")],
        lambda proc: [
            if_block(proc.arg("loud"), [
                set_var(p, s, "shouted", op_join(proc.arg("word"), text("!"))),
            ], [
                set_var(p, s, "shouted", text("quiet")),
            ]),
        ])
    _script(s, hat_flag(), [
        jump.call(num(5)),
        shout.call(text("hi"), boolean(True)),
    ])


@scenario("custom_block_warp", frames=8,
          description="Warp runs loops without per-iteration yields; non-warp yields",
          verifies=["procedures_definition", "procedures_call", "control_repeat",
                    "warp"])
def custom_block_warp(p: Project) -> None:
    s = p.sprite("Sprite1")
    for name in ("warp_count", "normal_count"):
        s.add_variable(name, 0)
    warp_inc = define_procedure(
        p, s, "warp_inc", "warp inc",
        [],
        lambda proc: [repeat(num(5), [change_var(p, s, "warp_count", num(1))])],
        warp=True)
    normal_inc = define_procedure(
        p, s, "normal_inc", "normal inc",
        [],
        lambda proc: [repeat(num(5), [change_var(p, s, "normal_count", num(1))])],
        warp=False)
    _script(s, hat_flag(), [
        warp_inc.call(),
        normal_inc.call(),
    ])


@scenario("custom_block_recursion", frames=10,
          description="Recursive custom block with warp off and on",
          verifies=["procedures_definition", "procedures_call",
                    "argument_reporter_string_number", "control_if",
                    "operator_gt", "warp"])
def custom_block_recursion(p: Project) -> None:
    s = p.sprite("Sprite1")
    for name in ("depth", "warp_depth", "done"):
        s.add_variable(name, 0)
    countdown = define_procedure(
        p, s, "countdown", "countdown %s",
        [("n", "number", "")],
        lambda proc: [
            if_block(op_gt(proc.arg("n"), num(0)), [
                change_var(p, s, "depth", num(1)),
                proc.call(op_sub(proc.arg("n"), num(1))),
                change_var(p, s, "depth", num(-1)),
            ], [
                set_var(p, s, "done", num(1)),
            ]),
        ],
        warp=False)
    warp_countdown = define_procedure(
        p, s, "warp_countdown", "warp countdown %s",
        [("n", "number", "")],
        lambda proc: [
            if_block(op_gt(proc.arg("n"), num(0)), [
                change_var(p, s, "warp_depth", num(1)),
                proc.call(op_sub(proc.arg("n"), num(1))),
                change_var(p, s, "warp_depth", num(-1)),
            ]),
        ],
        warp=True)
    _script(s, hat_flag(), [
        countdown.call(num(3)),
        warp_countdown.call(num(4)),
    ])


# -- sensing ----------------------------------------------------------------


@scenario("sensing_timer", frames=12,
          description="Timer reporter, reset and the when-timer-> hat",
          verifies=["sensing_timer", "sensing_resettimer",
                    "event_whengreaterthan", "control_wait"])
def sensing_timer(p: Project) -> None:
    s = p.sprite("Sprite1")
    for name in ("t0", "t1", "t2"):
        s.add_variable(name, 0)
    p.stage.add_variable("timer_hat", 0)
    _script(p.stage, hat_timer(0.15), [
        set_var(p, p.stage, "timer_hat", num(1)),
    ])
    _script(s, hat_flag(), [
        Block("sensing_resettimer"),
        set_var(p, s, "t0", get_timer()),
        wait(num(0.1)),
        set_var(p, s, "t1", get_timer()),
        Block("sensing_resettimer"),
        set_var(p, s, "t2", get_timer()),
    ])


@scenario("sensing_mouse", frames=8,
          description="Mouse position, mouse down and key pressed reporters",
          verifies=["sensing_mousex", "sensing_mousey", "sensing_mousedown",
                    "sensing_keypressed"],
          inputs={
              "mouse": [
                  {"frame": 1, "x": 10, "y": 20},
                  {"frame": 2, "down": True},
                  {"frame": 4, "down": False},
              ],
              "keys": [
                  {"frame": 3, "key": "space", "down": True},
                  {"frame": 5, "key": "space", "down": False},
              ],
          })
def sensing_mouse(p: Project) -> None:
    s = p.sprite("Sprite1")
    for name in ("mx", "my", "md", "kp"):
        s.add_variable(name, 0)
    _script(s, hat_flag(), [
        forever([
            set_var(p, s, "mx", get_mouse_x()),
            set_var(p, s, "my", get_mouse_y()),
            set_var(p, s, "md", get_mouse_down()),
            set_var(p, s, "kp", get_key_pressed("space")),
        ]),
    ])


@scenario("sensing_keyboard", frames=8,
          description="Key pressed polling with wait-until",
          verifies=["sensing_keypressed", "control_wait_until", "operator_not"],
          inputs={
              "keys": [
                  {"frame": 2, "key": "space", "down": True},
                  {"frame": 4, "key": "space", "down": False},
              ],
          })
def sensing_keyboard(p: Project) -> None:
    s = p.sprite("Sprite1")
    for name in ("pressed", "released"):
        s.add_variable(name, 0)
    _script(s, hat_flag(), [
        wait_until(get_key_pressed("space")),
        set_var(p, s, "pressed", num(1)),
        wait_until(op_not(get_key_pressed("space"))),
        set_var(p, s, "released", num(1)),
    ])


@scenario("sensing_of", frames=4,
          description="sensing_of for stage, sprite and variable properties",
          verifies=["sensing_of", "looks_costumenumbername", "motion_xposition"])
def sensing_of(p: Project) -> None:
    a = p.sprite("A")
    b = p.sprite("B", x=25, y=-15, direction=45, size=80)
    p.stage.add_variable("global_score", 42)
    b.add_variable("local_score", 7)
    for name in ("b_x", "b_dir", "b_costume", "b_costume_name",
                 "b_global", "b_local", "bd_number", "bd_name"):
        a.add_variable(name, 0)
    _script(a, hat_flag(), [
        set_var(p, a, "b_x", of_block("x position", text("B"))),
        set_var(p, a, "b_dir", of_block("direction", text("B"))),
        set_var(p, a, "b_costume", of_block("costume #", text("B"))),
        set_var(p, a, "b_costume_name", of_block("costume name", text("B"))),
        set_var(p, a, "b_global", of_block("global_score", text("_stage_"))),
        set_var(p, a, "b_local", of_block("local_score", text("B"))),
        set_var(p, a, "bd_number", of_block("backdrop #", text("_stage_"))),
        set_var(p, a, "bd_name", of_block("backdrop name", text("_stage_"))),
    ])


# -- operators --------------------------------------------------------------


@scenario("operators_arithmetic", frames=4,
          description="Arithmetic, join, letter, length and contains reporters",
          verifies=["operator_add", "operator_subtract", "operator_multiply",
                    "operator_divide", "operator_mod", "operator_round",
                    "operator_join", "operator_letter_of", "operator_length",
                    "operator_contains"])
def operators_arithmetic(p: Project) -> None:
    s = p.sprite("Sprite1")
    names = ["add", "sub", "mul", "div", "mod1", "mod2", "round1", "round2",
             "join", "letter", "length", "contains"]
    for name in names:
        s.add_variable(name, 0)
    _script(s, hat_flag(), [
        set_var(p, s, "add", op_add(num(2), num(3))),
        set_var(p, s, "sub", op_sub(num(10), num(4))),
        set_var(p, s, "mul", op_mul(num(6), num(7))),
        set_var(p, s, "div", op_div(num(7), num(2))),
        set_var(p, s, "mod1", op_mod(num(7), num(3))),
        set_var(p, s, "mod2", op_mod(num(-7), num(3))),
        set_var(p, s, "round1", op_round(num(2.5))),
        set_var(p, s, "round2", op_round(num(-2.5))),
        set_var(p, s, "join", op_join(text("a"), text("b"))),
        set_var(p, s, "letter", op_letter(num(2), text("abc"))),
        set_var(p, s, "length", op_length(text("hello"))),
        set_var(p, s, "contains", op_contains(text("hello"), text("ell"))),
    ])


@scenario("operators_comparisons", frames=4,
          description="Comparison and boolean operators with Scratch casting",
          verifies=["operator_lt", "operator_gt", "operator_equals",
                    "operator_and", "operator_or", "operator_not"])
def operators_comparisons(p: Project) -> None:
    s = p.sprite("Sprite1")
    names = ["eq_num", "eq_case", "lt", "gt", "str_eq", "and1", "or1", "not1"]
    for name in names:
        s.add_variable(name, 0)
    _script(s, hat_flag(), [
        set_var(p, s, "eq_num", op_eq(num(5), text("5"))),
        set_var(p, s, "eq_case", op_eq(text("Hello"), text("hello"))),
        set_var(p, s, "lt", op_lt(num(3), num(5))),
        set_var(p, s, "gt", op_gt(text("10"), text("9"))),
        set_var(p, s, "str_eq", op_eq(text("abc"), text("abd"))),
        set_var(p, s, "and1", op_and(bref(op_gt(num(2), num(1))),
                                      bref(op_lt(num(2), num(1))))),
        set_var(p, s, "or1", op_or(bref(op_gt(num(2), num(1))),
                                    bref(op_lt(num(2), num(1))))),
        set_var(p, s, "not1", op_not(bref(op_eq(num(1), num(2))))),
    ])


@scenario("operators_mathop", frames=4,
          description="Every mathop operator",
          verifies=["operator_mathop"])
def operators_mathop(p: Project) -> None:
    s = p.sprite("Sprite1")
    operators = ["abs", "floor", "ceiling", "sqrt", "sin", "cos", "tan",
                 "asin", "acos", "atan", "ln", "log", "e ^", "10 ^"]
    values = {
        "abs": -3.5, "floor": 2.7, "ceiling": 2.1, "sqrt": 9,
        "sin": 30, "cos": 60, "tan": 45, "asin": 1, "acos": 0, "atan": 1,
        "ln": math.e, "log": 100, "e ^": 1, "10 ^": 2,
    }
    for index, operator in enumerate(operators):
        name = f"m{index}"
        s.add_variable(name, 0)
    body = []
    for index, operator in enumerate(operators):
        body.append(set_var(p, s, f"m{index}",
                            op_mathop(operator, num(values[operator]))))
    _script(s, hat_flag(), body)


@scenario("operators_random_int", frames=10, seed=123456,
          description="Seeded integer random sequence",
          verifies=["operator_random"])
def operators_random_int(p: Project) -> None:
    s = p.sprite("Sprite1")
    p.stage.add_list("randoms", [])
    s.add_variable("coin", 0)
    _script(s, hat_flag(), [
        repeat(num(6), [
            list_add(p, p.stage, "randoms", op_random(num(1), num(10)), global_=True),
        ]),
        set_var(p, s, "coin", op_random(num(0), num(1))),
    ])


@scenario("operators_random_float", frames=4, seed=42,
          description="Seeded floating-point random sequence",
          verifies=["operator_random"])
def operators_random_float(p: Project) -> None:
    s = p.sprite("Sprite1")
    for name in ("r1", "r2", "r3"):
        s.add_variable(name, 0)
    _script(s, hat_flag(), [
        set_var(p, s, "r1", op_random(text("0.0"), text("1.0"))),
        set_var(p, s, "r2", op_random(text("-5.5"), text("5.5"))),
        set_var(p, s, "r3", op_random(num(-2), num(2))),
    ])


# -- variables and lists ----------------------------------------------------


@scenario("variables_scope", frames=4,
          description="Same-named local and global variables on two sprites",
          verifies=["data_setvariableto", "data_changevariableby", "data_variable",
                    "data_showvariable", "data_hidevariable"])
def variables_scope(p: Project) -> None:
    a = p.sprite("A")
    b = p.sprite("B")
    p.stage.add_variable("score", 100)
    a.add_variable("score", 1)
    b.add_variable("score", 2)
    for target in (a, b):
        target.add_variable("read_local", 0)
        target.add_variable("read_global", 0)
    _script(a, hat_flag(), [
        set_var(p, a, "score", num(5)),
        set_var(p, a, "score", num(110), global_=True),
        set_var(p, a, "read_local", get_var(p, a, "score")),
        set_var(p, a, "read_global", get_var(p, a, "score", global_=True)),
        Block("data_showvariable", {}, {"VARIABLE": p.var_field(a, "score")}),
        Block("data_hidevariable", {}, {"VARIABLE": p.var_field(a, "score")}),
    ])
    _script(b, hat_flag(), [
        set_var(p, b, "score", num(7)),
        set_var(p, b, "read_local", get_var(p, b, "score")),
    ])


@scenario("lists_basic", frames=6,
          description="List mutation and reporter blocks",
          verifies=["data_addtolist", "data_deleteoflist", "data_deletealloflist",
                    "data_insertatlist", "data_replaceitemoflist",
                    "data_itemoflist", "data_itemnumoflist",
                    "data_lengthoflist", "data_listcontainsitem",
                    "data_listcontents"])
def lists_basic(p: Project) -> None:
    s = p.sprite("Sprite1")
    s.add_list("items", ["aa", "bb"])
    s.add_list("empty", ["x"])
    for name in ("item", "idx", "len", "has", "contents", "empty_len"):
        s.add_variable(name, 0)
    _script(s, hat_flag(), [
        list_add(p, s, "items", text("cc")),
        list_insert(p, s, "items", num(1), text("zz")),
        list_replace(p, s, "items", num(2), text("xx")),
        list_delete(p, s, "items", num(3)),
        set_var(p, s, "item", list_item(p, s, "items", num(2))),
        set_var(p, s, "idx", list_index_of(p, s, "items", text("cc"))),
        set_var(p, s, "len", list_length(p, s, "items")),
        set_var(p, s, "has", list_contains(p, s, "items", text("xx"))),
        set_var(p, s, "contents", list_contents(p, s, "items")),
        list_delete_all(p, s, "empty"),
        set_var(p, s, "empty_len", list_length(p, s, "empty")),
    ])


@scenario("lists_global", frames=4,
          description="Same-named local and global lists",
          verifies=["data_addtolist", "data_itemoflist", "data_lengthoflist",
                    "data_listcontents"])
def lists_global(p: Project) -> None:
    s = p.sprite("Sprite1")
    p.stage.add_list("scores", [10, 20])
    s.add_list("scores", [1, 2])
    for name in ("local_len", "global_len", "local_last", "global_last"):
        s.add_variable(name, 0)
    _script(s, hat_flag(), [
        list_add(p, s, "scores", num(3)),
        list_add(p, p.stage, "scores", num(30), global_=True),
        set_var(p, s, "local_len", list_length(p, s, "scores")),
        set_var(p, s, "global_len", list_length(p, s, "scores", global_=True)),
        set_var(p, s, "local_last", list_item(p, s, "scores", num(3))),
        set_var(p, s, "global_last",
                list_item(p, s, "scores", num(3), global_=True)),
    ])


# -- pen --------------------------------------------------------------------


@scenario("pen_basic", frames=6,
          description="Pen state, color parameters, size and stamp",
          verifies=["pen_clear", "pen_penDown", "pen_penUp", "pen_stamp",
                    "pen_setPenColorToColor", "pen_changePenColorParamBy",
                    "pen_setPenColorParamTo", "pen_changePenSizeBy",
                    "pen_setPenSizeTo", "pen_setPenShadeToNumber",
                    "pen_changePenShadeBy", "pen_setPenHueToNumber",
                    "pen_changePenHueBy"])
def pen_basic(p: Project) -> None:
    s = p.sprite("Sprite1")
    _script(s, hat_flag(), [
        Block("pen_clear"),
        Block("pen_penDown"),
        Block("pen_setPenColorToColor", {"COLOR": color("#ff0000")}),
        Block("pen_setPenSizeTo", {"SIZE": num(5)}),
        Block("motion_movesteps", {"STEPS": num(10)}),
        Block("motion_changexby", {"DX": num(10)}),
        Block("pen_penUp"),
        Block("pen_stamp"),
        Block("pen_setPenColorParamTo", {"VALUE": num(50)},
               {"COLOR_PARAM": ["saturation", None]}),
        Block("pen_changePenColorParamBy", {"VALUE": num(10)},
               {"COLOR_PARAM": ["brightness", None]}),
        Block("pen_changePenSizeBy", {"SIZE": num(2)}),
        Block("pen_setPenShadeToNumber", {"SHADE": num(30)}),
        Block("pen_changePenShadeBy", {"SHADE": num(5)}),
        Block("pen_setPenHueToNumber", {"HUE": num(100)}),
        Block("pen_changePenHueBy", {"HUE": num(10)}),
        Block("pen_penDown"),
        Block("motion_movesteps", {"STEPS": num(5)}),
    ])


# -- multi-sprite and layers ------------------------------------------------


@scenario("multiple_sprites", frames=4,
          description="Three sprites with independent scripts and variables",
          verifies=["multiple targets", "event_whenflagclicked",
                    "data_setvariableto", "motion_gotoxy"])
def multiple_sprites(p: Project) -> None:
    p.stage.add_variable("started", 0)
    for index, name in enumerate(("A", "B", "C")):
        s = p.sprite(name, x=index * 30, y=index * -20)
        s.add_variable("id", index + 1)
        _script(s, hat_flag(), [
            change_var(p, p.stage, "started", num(1), global_=True),
            Block("motion_gotoxy", {"X": num(20 + index * 10),
                                    "Y": num(-10 - index * 5)}),
            set_var(p, s, "id", op_add(get_var(p, s, "id"), num(10))),
        ])


@scenario("layer_order", frames=3,
          description="Go to front changes the target order",
          verifies=["looks_gotofrontback"])
def layer_order(p: Project) -> None:
    a = p.sprite("A")
    p.sprite("B")
    p.sprite("C")
    _script(a, hat_flag(), [Block("looks_gotofrontback",
                                  fields={"FRONT_BACK": ["front", None]})])


@scenario("layer_order_forward", frames=3,
          description="Move one layer forward changes the target order",
          verifies=["looks_goforwardbackwardlayers"])
def layer_order_forward(p: Project) -> None:
    p.sprite("A")
    b = p.sprite("B")
    p.sprite("C")
    _script(b, hat_flag(), [
        Block("looks_goforwardbackwardlayers", {"NUM": num(1)},
               {"FORWARD_BACKWARD": ["forward", None]}),
    ])


@scenario("stage_script", frames=4,
          description="Stage-level scripts, variables and say bubble",
          verifies=["event_whenflagclicked on stage", "looks_say",
                    "data_setvariableto"])
def stage_script(p: Project) -> None:
    p.stage.add_variable("stage_var", 0)
    _script(p.stage, hat_flag(), [
        set_var(p, p.stage, "stage_var", num(7)),
        Block("looks_say", {"MESSAGE": text("stage says hi")}),
    ])


# ---------------------------------------------------------------------------
# Generation


def build_scenario(scenario_obj: Scenario) -> tuple[bytes, dict[str, Any]]:
    project = Project(scenario_obj.name)
    scenario_obj.build(project)
    project_json = project.to_json()
    payload = json.dumps(project_json, indent=1, sort_keys=True).encode("utf-8")
    return payload, project.assets.files


def write_sb3(path: Path, project_json: bytes, assets: dict[str, bytes]) -> None:
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as archive:
        info = zipfile.ZipInfo("project.json", (1980, 1, 1, 0, 0, 0))
        info.compress_type = zipfile.ZIP_DEFLATED
        info.external_attr = 0o644 << 16
        archive.writestr(info, project_json)
        for name in sorted(assets):
            info = zipfile.ZipInfo(name, (1980, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o644 << 16
            archive.writestr(info, assets[name])


def generate(out_dir: Path, manifest_path: Path,
             only: set[str] | None = None) -> list[dict[str, Any]]:
    out_dir.mkdir(parents=True, exist_ok=True)
    entries: list[dict[str, Any]] = []
    for scenario_obj in SCENARIOS:
        if only and scenario_obj.name not in only:
            continue
        project_json, assets = build_scenario(scenario_obj)
        sb3_path = out_dir / f"{scenario_obj.name}.sb3"
        write_sb3(sb3_path, project_json, assets)
        digest = hashlib.sha256(project_json).hexdigest()
        entry = {
            "name": scenario_obj.name,
            "description": scenario_obj.description,
            "verifies": scenario_obj.verifies,
            "frames": scenario_obj.frames,
            "seed": scenario_obj.seed,
            "inputs": scenario_obj.inputs or {},
            "project_sha256": digest,
            "assets": sorted(assets),
            "path": f"generated/{scenario_obj.name}.sb3",
        }
        entries.append(entry)
        (out_dir / f"{scenario_obj.name}.manifest.json").write_text(
            json.dumps(entry, indent=1, sort_keys=True) + "\n", encoding="utf-8")
        if scenario_obj.inputs:
            (out_dir / f"{scenario_obj.name}.inputs.json").write_text(
                json.dumps(scenario_obj.inputs, indent=1, sort_keys=True) + "\n",
                encoding="utf-8")
    aggregate = {
        "agent": AGENT,
        "generated_by": "tests/gen_fixtures.py",
        "scenarios": entries,
    }
    manifest_path.parent.mkdir(parents=True, exist_ok=True)
    manifest_path.write_text(
        json.dumps(aggregate, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    (out_dir / "manifest.json").write_text(
        json.dumps(aggregate, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    return entries


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=DEFAULT_OUT,
                        help="output directory for generated .sb3 files")
    parser.add_argument("--manifest", type=Path, default=DEFAULT_MANIFEST,
                        help="aggregate manifest path")
    parser.add_argument("--only", action="append", default=None,
                        help="generate only this scenario (repeatable)")
    parser.add_argument("--list", action="store_true", help="list scenarios")
    args = parser.parse_args(argv)
    if args.list:
        for scenario_obj in SCENARIOS:
            print(f"{scenario_obj.name:24s} frames={scenario_obj.frames:<3d} "
                  f"seed={scenario_obj.seed}  {scenario_obj.description}")
        return 0
    entries = generate(args.out, args.manifest, set(args.only) if args.only else None)
    print(f"generated {len(entries)} fixtures in {args.out}")
    print(f"wrote manifest {args.manifest}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
