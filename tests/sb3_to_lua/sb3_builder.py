"""Small .sb3 builder used by the sb3_to_lua tests.

The builder produces ordinary Scratch 3 project JSON.  Inputs can be given as
raw sb3 arrays or with the helpers below (``num``, ``text``, ``menu`` ...).
"""

from __future__ import annotations

import json
import struct
import zipfile
import zlib
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any


DEFAULT_SVG = (
    b'<svg xmlns="http://www.w3.org/2000/svg" width="4" height="4">'
    b'<rect width="4" height="4" fill="#f00"/></svg>'
)


def wav_bytes(samples: int = 0, rate: int = 44100) -> bytes:
    data = b"\x00\x00" * samples
    return (
        b"RIFF"
        + struct.pack("<I", 36 + len(data))
        + b"WAVE"
        + b"fmt "
        + struct.pack("<IHHIIHH", 16, 1, 1, rate, rate * 2, 2, 16)
        + b"data"
        + struct.pack("<I", len(data))
        + data
    )


def png_bytes(width: int, height: int) -> bytes:
    raw = b"".join(b"\x00" + b"\x00\x00\x00\x00" * width for _ in range(height))

    def chunk(kind: bytes, payload: bytes) -> bytes:
        return (
            struct.pack(">I", len(payload))
            + kind
            + payload
            + struct.pack(">I", zlib.crc32(kind + payload) & 0xFFFFFFFF)
        )

    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(raw))
        + chunk(b"IEND", b"")
    )


def num(value: Any) -> list[Any]:
    return [1, [4, str(value)]]


def positive(value: Any) -> list[Any]:
    return [1, [6, str(value)]]


def integer(value: Any) -> list[Any]:
    return [1, [7, str(value)]]


def angle(value: Any) -> list[Any]:
    return [1, [8, str(value)]]


def color(value: str) -> list[Any]:
    return [1, [9, value]]


def text(value: Any) -> list[Any]:
    return [1, [10, str(value)]]


def broadcast(name: str, ident: str = "bc1") -> list[Any]:
    return [1, [11, name, ident]]


def var(name: str, ident: str) -> list[Any]:
    return [1, [12, name, ident]]


def list_ref(name: str, ident: str) -> list[Any]:
    return [1, [13, name, ident]]


@dataclass
class Raw:
    value: list[Any]


@dataclass
class Menu:
    opcode: str
    fields: dict[str, list[Any]]


@dataclass
class Shadow:
    block: "Block"


@dataclass
class Obscured:
    block: "Block | None"
    shadow: "Block | Menu"


@dataclass
class Block:
    opcode: str
    inputs: dict[str, Any] = field(default_factory=dict)
    fields: dict[str, list[Any]] = field(default_factory=dict)
    mutation: dict[str, Any] | None = None
    shadow: bool = False
    top_level: bool = False
    x: float = 0
    y: float = 0
    body: list["Block"] = field(default_factory=list)
    orelse: list["Block"] = field(default_factory=list)
    substack: str = "SUBSTACK"
    substack2: str = "SUBSTACK2"
    id: str | None = None


def B(opcode: str, **kwargs: Any) -> Block:
    return Block(opcode, **kwargs)


def encode_mutation(mutation: dict[str, Any]) -> dict[str, str]:
    encoded: dict[str, str] = {}
    for key, value in mutation.items():
        if key in (
            "argumentids",
            "argumentnames",
            "argumentdefaults",
            "argumenttypes",
        ) and isinstance(value, (list, tuple)):
            encoded[key] = json.dumps(list(value))
        elif key == "warp":
            encoded[key] = "true" if value in (True, "true") else "false"
        else:
            encoded[key] = str(value)
    return encoded


class TargetBuilder:
    def __init__(
        self, project: "ProjectBuilder", name: str, is_stage: bool, index: int
    ) -> None:
        self.project = project
        self.name = name
        self.is_stage = is_stage
        self.index = index
        self.variables: dict[str, list[Any]] = {}
        self.lists: dict[str, list[Any]] = {}
        self.broadcasts: dict[str, str] = {}
        self.costumes: list[dict[str, Any]] = []
        self.sounds: list[dict[str, Any]] = []
        self.scripts: list[Block] = []
        self.procedures: list[Block] = []
        self.fields: dict[str, Any] = {}
        self.blocks: dict[str, dict[str, Any]] = {}
        self._counter = 0
        self._var_counter = 0
        self._list_counter = 0
        self._broadcast_counter = 0
        self._script_y = 0

    # -- project data -------------------------------------------------------

    def variable(self, name: str, value: Any, ident: str | None = None) -> str:
        if ident is None:
            self._var_counter += 1
            ident = f"v{self.index}_{self._var_counter}"
        self.variables[ident] = [name, value]
        return ident

    def list_var(
        self, name: str, items: list[Any] | None = None, ident: str | None = None
    ) -> str:
        if ident is None:
            self._list_counter += 1
            ident = f"l{self.index}_{self._list_counter}"
        self.lists[ident] = [name, list(items or [])]
        return ident

    def broadcast(self, name: str, ident: str | None = None) -> str:
        if ident is None:
            self._broadcast_counter += 1
            ident = f"bc{self._broadcast_counter}"
        self.broadcasts[ident] = name
        return ident

    def costume(
        self,
        name: str,
        *,
        md5ext: str | None = None,
        resolution: int = 1,
        cx: Any = 0,
        cy: Any = 0,
        data_format: str = "svg",
        asset_bytes: bytes | None = None,
        rotation_center_x: Any | None = None,
        rotation_center_y: Any | None = None,
    ) -> str:
        if md5ext is None:
            md5ext = f"asset{len(self.project.assets) + 1}.{data_format}"
        if asset_bytes is None:
            asset_bytes = DEFAULT_SVG
        self.project.add_asset(md5ext, asset_bytes)
        if rotation_center_x is None:
            rotation_center_x = cx * resolution
        if rotation_center_y is None:
            rotation_center_y = cy * resolution
        asset_id = md5ext.rsplit(".", 1)[0]
        self.costumes.append(
            {
                "name": name,
                "bitmapResolution": resolution,
                "dataFormat": data_format,
                "assetId": asset_id,
                "md5ext": md5ext,
                "rotationCenterX": rotation_center_x,
                "rotationCenterY": rotation_center_y,
            }
        )
        return md5ext

    def sound(
        self,
        name: str,
        *,
        md5ext: str | None = None,
        rate: int = 44100,
        sample_count: int = 4410,
        data_format: str = "wav",
        asset_bytes: bytes | None = None,
    ) -> str:
        if md5ext is None:
            md5ext = f"sound{len(self.project.assets) + 1}.{data_format}"
        if asset_bytes is None:
            asset_bytes = wav_bytes()
        self.project.add_asset(md5ext, asset_bytes)
        self.sounds.append(
            {
                "name": name,
                "assetId": md5ext.rsplit(".", 1)[0],
                "md5ext": md5ext,
                "rate": rate,
                "sampleCount": sample_count,
                "dataFormat": data_format,
            }
        )
        return md5ext

    # -- blocks -------------------------------------------------------------

    def script(
        self,
        hat_opcode: str,
        *,
        inputs: dict[str, Any] | None = None,
        fields: dict[str, list[Any]] | None = None,
        body: list[Block] | None = None,
        x: float = 0,
        y: float | None = None,
    ) -> Block:
        if y is None:
            y = self._script_y
            self._script_y += 100
        block = Block(
            hat_opcode,
            inputs=inputs or {},
            fields=fields or {},
            top_level=True,
            x=x,
            y=y,
            body=body or [],
        )
        self.scripts.append(block)
        return block

    def procedure(
        self,
        proccode: str,
        params: list[tuple[str, str, Any]] | None = None,
        *,
        warp: bool = False,
        body: list[Block] | None = None,
        arg_ids: list[str] | None = None,
    ) -> Block:
        params = params or []
        if arg_ids is None:
            arg_ids = [f"arg{index + 1}" for index in range(len(params))]
        prototype_inputs: dict[str, Any] = {}
        for arg_id, (name, param_type, _default) in zip(arg_ids, params):
            reporter = (
                "argument_reporter_boolean"
                if param_type == "boolean"
                else "argument_reporter_string_number"
            )
            prototype_inputs[arg_id] = Menu(reporter, {"VALUE": [name, None]})
        mutation = {
            "proccode": proccode,
            "argumentids": arg_ids,
            "argumentnames": [name for name, _, _ in params],
            "argumentdefaults": [default for _, _, default in params],
            "argumenttypes": [param_type for _, param_type, _ in params],
            "warp": warp,
        }
        prototype = Block(
            "procedures_prototype",
            inputs=prototype_inputs,
            mutation=mutation,
            shadow=True,
        )
        definition = Block(
            "procedures_definition",
            inputs={"custom_block": Shadow(prototype)},
            top_level=True,
            y=self._script_y,
            body=body or [],
        )
        self._script_y += 100
        self.procedures.append(definition)
        return definition

    def call(
        self,
        proccode: str,
        args: dict[str, Any] | None = None,
        *,
        arg_ids: list[str] | None = None,
        warp: bool = False,
    ) -> Block:
        args = args or {}
        if arg_ids is None:
            arg_ids = list(args.keys()) or [
                f"arg{index + 1}" for index in range(len(args))
            ]
        return Block(
            "procedures_call",
            inputs=args,
            mutation={
                "proccode": proccode,
                "argumentids": arg_ids,
                "warp": warp,
            },
        )

    # -- serialization ------------------------------------------------------

    def _new_id(self) -> str:
        self._counter += 1
        return f"b{self._counter}"

    def _encode_input(self, value: Any, parent_id: str) -> Any:
        if isinstance(value, Block):
            return [2, self._emit_block(value, parent_id)]
        if isinstance(value, Menu):
            menu = Block(value.opcode, fields=value.fields, shadow=True)
            return [1, self._emit_block(menu, parent_id)]
        if isinstance(value, Shadow):
            return [1, self._emit_block(value.block, parent_id)]
        if isinstance(value, Obscured):
            block_id = (
                self._emit_block(value.block, parent_id)
                if value.block is not None
                else None
            )
            shadow = value.shadow
            if isinstance(shadow, Menu):
                shadow = Block(shadow.opcode, fields=shadow.fields, shadow=True)
            shadow_id = self._emit_block(shadow, parent_id)
            return [3, block_id, shadow_id]
        if isinstance(value, Raw):
            return value.value
        if isinstance(value, list):
            return value
        raise TypeError(f"unsupported input value {value!r}")

    def _emit_block(self, block: Block, parent: str | None) -> str:
        if block.id is None:
            block.id = self._new_id()
        block_id = block.id
        inputs: dict[str, Any] = {}
        for name, value in block.inputs.items():
            inputs[name] = self._encode_input(value, block_id)
        next_id = None
        if block.body:
            first = self._emit_chain(block.body, block_id)
            if block.top_level or block.opcode == "procedures_definition":
                next_id = first
            else:
                inputs[block.substack] = [2, first]
        if block.orelse:
            first = self._emit_chain(block.orelse, block_id)
            inputs[block.substack2] = [2, first]
        record: dict[str, Any] = {
            "opcode": block.opcode,
            "next": next_id,
            "parent": parent,
            "inputs": inputs,
            "fields": {key: list(value) for key, value in block.fields.items()},
            "shadow": block.shadow,
            "topLevel": block.top_level,
        }
        if block.mutation is not None:
            record["mutation"] = encode_mutation(block.mutation)
        if block.top_level:
            record["x"] = block.x
            record["y"] = block.y
        self.blocks[block_id] = record
        return block_id

    def _emit_chain(self, chain: list[Block], parent: str) -> str:
        first: str | None = None
        previous: str | None = None
        for block in chain:
            block_id = self._emit_block(block, parent if first is None else previous)
            if first is None:
                first = block_id
            if previous is not None:
                self.blocks[previous]["next"] = block_id
            previous = block_id
        if first is None:
            raise ValueError("empty block chain")
        return first

    def to_json(self) -> dict[str, Any]:
        for script in self.scripts:
            self._emit_block(script, None)
        for procedure in self.procedures:
            self._emit_block(procedure, None)
        if self.is_stage:
            data: dict[str, Any] = {
                "isStage": True,
                "name": self.name,
                "variables": self.variables,
                "lists": self.lists,
                "broadcasts": self.broadcasts,
                "blocks": self.blocks,
                "comments": {},
                "currentCostume": self.fields.get("currentCostume", 0),
                "costumes": self.costumes,
                "sounds": self.sounds,
                "volume": self.fields.get("volume", 100),
                "layerOrder": self.fields.get("layerOrder", 0),
                "tempo": self.fields.get("tempo", 60),
                "videoTransparency": self.fields.get("videoTransparency", 50),
                "videoState": self.fields.get("videoState", "off"),
                "textToSpeechLanguage": self.fields.get("textToSpeechLanguage"),
            }
        else:
            data = {
                "isStage": False,
                "name": self.name,
                "variables": self.variables,
                "lists": self.lists,
                "broadcasts": {},
                "blocks": self.blocks,
                "comments": {},
                "currentCostume": self.fields.get("currentCostume", 0),
                "costumes": self.costumes,
                "sounds": self.sounds,
                "volume": self.fields.get("volume", 100),
                "layerOrder": self.fields.get("layerOrder", self.index),
                "visible": self.fields.get("visible", True),
                "x": self.fields.get("x", 0),
                "y": self.fields.get("y", 0),
                "size": self.fields.get("size", 100),
                "direction": self.fields.get("direction", 90),
                "draggable": self.fields.get("draggable", False),
                "rotationStyle": self.fields.get("rotationStyle", "all around"),
            }
        return data


class ProjectBuilder:
    def __init__(self, name: str = "Test") -> None:
        self.name = name
        self.assets: dict[str, bytes] = {}
        self.stage = TargetBuilder(self, "Stage", True, 0)
        self.sprites: list[TargetBuilder] = []

    def sprite(self, name: str, **fields: Any) -> TargetBuilder:
        target = TargetBuilder(self, name, False, len(self.sprites) + 1)
        target.fields.update(fields)
        self.sprites.append(target)
        return target

    def add_asset(self, md5ext: str, data: bytes) -> None:
        self.assets[md5ext] = data

    def save(self, path: str | Path) -> Path:
        destination = Path(path)
        project = {
            "targets": [self.stage.to_json()]
            + [sprite.to_json() for sprite in self.sprites],
            "monitors": [],
            "extensions": [],
            "meta": {
                "semver": "3.0.0",
                "vm": "0.2.0",
                "agent": "sb3_to_lua tests",
                "name": self.name,
            },
        }
        destination.parent.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(destination, "w", zipfile.ZIP_DEFLATED) as archive:
            archive.writestr("project.json", json.dumps(project, ensure_ascii=False))
            for name, data in self.assets.items():
                archive.writestr(name, data)
        return destination
