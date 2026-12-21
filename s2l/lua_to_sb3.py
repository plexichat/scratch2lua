#!/usr/bin/env python3
"""Compile a Lua 5.4 project specification into a Scratch 3 (``.sb3``) project.

This module is intentionally self-contained: it depends only on the Python
standard library and owns its Lua lexer, Lua parser, project-spec reader and
Scratch block-graph writer.  It implements the canonical format described in
``docs/SPEC.md`` section 3 plus the hand-written dialect in section 5.

Public entry point::

    compile_file(lua_path, out_sb3, *, assets_dir=None, optimize=3) -> dict

Command line::

    python -m s2l.lua_to_sb3 INPUT.lua -o OUT.sb3 [--assets DIR] [-O/--opt 0..3]
"""

from __future__ import annotations

import argparse
import bisect
import hashlib
import json
import os
import re
import struct
import sys
import zipfile
import zlib
from dataclasses import dataclass, field
from typing import Any, Iterable, Optional

__all__ = ["compile_file", "compile_source", "CompileError", "LuaSyntaxError"]


# ---------------------------------------------------------------------------
# Errors
# ---------------------------------------------------------------------------


class CompileError(Exception):
    """A source-located compile error.

    ``str(error)`` is always ``path:line:column: message`` when a path is
    known, which is the format expected by editors and the test suite.
    """

    def __init__(
        self,
        message: str,
        *,
        path: Optional[str] = None,
        line: Optional[int] = None,
        col: Optional[int] = None,
    ) -> None:
        self.message = message
        self.path = path
        self.line = line
        self.col = col
        super().__init__(str(self))

    def __str__(self) -> str:
        if self.path is not None and self.line is not None and self.col is not None:
            return f"{self.path}:{self.line}:{self.col}: {self.message}"
        if self.line is not None and self.col is not None:
            return f"{self.line}:{self.col}: {self.message}"
        return self.message


class LuaSyntaxError(CompileError):
    """A lexical or syntactic error in Lua input."""


def _error(
    message: str,
    *,
    path: Optional[str] = None,
    line: Optional[int] = None,
    col: Optional[int] = None,
) -> CompileError:
    return CompileError(message, path=path, line=line, col=col)


# ---------------------------------------------------------------------------
# Lexer
# ---------------------------------------------------------------------------

KEYWORDS = {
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

# Longest operators first.  Lua 5.4 operators, including the bitwise ones that
# the compiler later rejects with a clear message.
_OPERATORS = (
    "...",
    "..",
    "::",
    "==",
    "~=",
    "<=",
    ">=",
    "//",
    "<<",
    ">>",
    "+",
    "-",
    "*",
    "/",
    "%",
    "^",
    "#",
    "&",
    "~",
    "|",
    "<",
    ">",
    "=",
    "(",
    ")",
    "{",
    "}",
    "[",
    "]",
    ";",
    ":",
    ",",
    ".",
)

_DECIMAL_NUMBER = re.compile(
    r"(?:[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?|\.[0-9]+(?:[eE][+-]?[0-9]+)?)"
)
_HEX_NUMBER = re.compile(
    r"0[xX](?:[0-9a-fA-F]+(?:\.[0-9a-fA-F]*)?|\.[0-9a-fA-F]+)(?:[pP][+-]?[0-9]+)?"
)

_ESCAPES = {
    "a": "\a",
    "b": "\b",
    "f": "\f",
    "n": "\n",
    "r": "\r",
    "t": "\t",
    "v": "\v",
    "\\": "\\",
    '"': '"',
    "'": "'",
}


@dataclass
class Token:
    kind: str  # name | keyword | number | string | op | eof
    value: Any
    line: int
    col: int
    index: int


def _decode_lua_bytes(data: bytearray) -> str:
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError:
        return data.decode("latin-1")


class Lexer:
    def __init__(self, source: str, path: Optional[str] = None) -> None:
        self.source = source
        self.path = path
        self.line_starts = [0]
        for match in re.finditer("\n", source):
            self.line_starts.append(match.end())
        self.tokens: list[Token] = []

    # -- utilities -----------------------------------------------------
    def _loc(self, index: int) -> tuple[int, int]:
        line_idx = bisect.bisect_right(self.line_starts, index) - 1
        return line_idx + 1, index - self.line_starts[line_idx] + 1

    def _fail(self, message: str, index: int) -> None:
        line, col = self._loc(index)
        raise LuaSyntaxError(message, path=self.path, line=line, col=col)

    def _long_level(self, index: int) -> int:
        """Return the '=' count of a long bracket at *index*, or -1."""
        if index >= len(self.source) or self.source[index] != "[":
            return -1
        cursor = index + 1
        while cursor < len(self.source) and self.source[cursor] == "=":
            cursor += 1
        if cursor < len(self.source) and self.source[cursor] == "[":
            return cursor - index - 1
        return -1

    def _skip_long(self, index: int, level: int, *, is_comment: bool) -> int:
        opener_len = level + 2
        cursor = index + opener_len
        # Lua skips a newline immediately after the opening long bracket.
        if cursor < len(self.source):
            if self.source.startswith("\r\n", cursor):
                cursor += 2
            elif self.source[cursor] in "\r\n":
                cursor += 1
        closer = "]" + "=" * level + "]"
        end = self.source.find(closer, cursor)
        if end < 0:
            kind = "comment" if is_comment else "string"
            self._fail(f"unfinished long {kind} (missing {closer})", index)
        return end + len(closer)

    def _read_short_string(self, index: int) -> tuple[str, int]:
        quote = self.source[index]
        cursor = index + 1
        out = bytearray()
        n = len(self.source)
        while cursor < n:
            ch = self.source[cursor]
            if ch == quote:
                return _decode_lua_bytes(out), cursor + 1
            if ch in "\r\n":
                self._fail("unfinished string", index)
            if ch != "\\":
                out.extend(ch.encode("utf-8"))
                cursor += 1
                continue
            cursor += 1
            if cursor >= n:
                self._fail("unfinished string", index)
            esc = self.source[cursor]
            if esc in _ESCAPES:
                out.extend(_ESCAPES[esc].encode("utf-8"))
                cursor += 1
            elif esc in "\r\n":
                # Escaped newline becomes '\n'; allow CRLF.
                if esc == "\r" and cursor + 1 < n and self.source[cursor + 1] == "\n":
                    cursor += 2
                else:
                    cursor += 1
                out.append(10)
            elif esc.isdigit():
                start = cursor
                while cursor < n and cursor - start < 3 and self.source[cursor].isdigit():
                    cursor += 1
                value = int(self.source[start:cursor])
                if value > 255:
                    self._fail("decimal escape too large", start)
                out.append(value)
            elif esc == "x":
                start = cursor + 1
                digits = self.source[start : start + 2]
                if len(digits) != 2 or not all(c in "0123456789abcdefABCDEF" for c in digits):
                    self._fail("hexadecimal digit expected", cursor)
                out.append(int(digits, 16))
                cursor = start + 2
            elif esc == "z":
                cursor += 1
                while cursor < n and self.source[cursor].isspace():
                    cursor += 1
            elif esc == "u":
                if cursor + 1 >= n or self.source[cursor + 1] != "{":
                    self._fail("missing '{' in \\u{xxxx}", cursor)
                close = self.source.find("}", cursor + 2)
                if close < 0:
                    self._fail("missing '}' in \\u{xxxx}", cursor)
                digits = self.source[cursor + 2 : close]
                if not digits or len(digits) > 8 or not all(
                    c in "0123456789abcdefABCDEF" for c in digits
                ):
                    self._fail("hexadecimal digit expected in \\u{xxxx}", cursor)
                codepoint = int(digits, 16)
                if codepoint > 0x10FFFF:
                    self._fail("UTF-8 value too large", cursor)
                out.extend(chr(codepoint).encode("utf-8"))
                cursor = close + 1
            else:
                self._fail(f"invalid escape sequence '\\{esc}'", cursor - 1)
        self._fail("unfinished string", index)
        raise AssertionError("unreachable")

    def _read_number(self, index: int) -> tuple[Any, int]:
        text = self.source[index:]
        match = _HEX_NUMBER.match(text)
        if match:
            literal = match.group(0)
            end = index + len(literal)
            if end < len(self.source) and (
                self.source[end].isalnum() or self.source[end] == "_"
            ):
                self._fail("malformed number", index)
            if "." in literal or "p" in literal or "P" in literal:
                try:
                    value: Any = float.fromhex(literal)
                except ValueError:
                    self._fail("malformed hexadecimal number", index)
            else:
                value = int(literal, 16)
            return value, end
        match = _DECIMAL_NUMBER.match(text)
        if not match:
            self._fail("malformed number", index)
        literal = match.group(0)
        end = index + len(literal)
        if end < len(self.source) and (
            self.source[end].isalnum() or self.source[end] == "_"
        ):
            self._fail("malformed number", index)
        if any(c in literal for c in ".eE"):
            value = float(literal)
        else:
            value = int(literal)
        return value, end

    def tokenize(self) -> list[Token]:
        source = self.source
        n = len(source)
        i = 0
        while i < n:
            ch = source[i]
            if ch in " \t\r\n\f\v":
                i += 1
                continue
            if ch == "-" and source.startswith("--", i):
                level = self._long_level(i + 2)
                if level >= 0:
                    i = self._skip_long(i + 2, level, is_comment=True)
                else:
                    newline = source.find("\n", i + 2)
                    i = n if newline < 0 else newline + 1
                continue
            if ch == "[":
                level = self._long_level(i)
                if level >= 0:
                    start_line, start_col = self._loc(i)
                    value, end = self._skip_long_value(i, level)
                    self.tokens.append(
                        Token("string", value, start_line, start_col, i)
                    )
                    i = end
                    continue
            if ch in "\"'":
                start_line, start_col = self._loc(i)
                value, end = self._read_short_string(i)
                self.tokens.append(
                    Token("string", value, start_line, start_col, i)
                )
                i = end
                continue
            if ch.isdigit() or (ch == "." and i + 1 < n and source[i + 1].isdigit()):
                start_line, start_col = self._loc(i)
                value, end = self._read_number(i)
                self.tokens.append(
                    Token("number", value, start_line, start_col, i)
                )
                i = end
                continue
            if ch.isalpha() or ch == "_":
                end = i + 1
                while end < n and (source[end].isalnum() or source[end] == "_"):
                    end += 1
                word = source[i:end]
                line, col = self._loc(i)
                kind = "keyword" if word in KEYWORDS else "name"
                self.tokens.append(Token(kind, word, line, col, i))
                i = end
                continue
            for op in _OPERATORS:
                if source.startswith(op, i):
                    line, col = self._loc(i)
                    self.tokens.append(Token("op", op, line, col, i))
                    i += len(op)
                    break
            else:
                self._fail(f"unexpected symbol {ch!r}", i)
        line, col = self._loc(n)
        self.tokens.append(Token("eof", None, line, col, n))
        return self.tokens

    def _skip_long_value(self, index: int, level: int) -> tuple[str, int]:
        opener_len = level + 2
        cursor = index + opener_len
        if cursor < len(self.source):
            if self.source.startswith("\r\n", cursor):
                cursor += 2
            elif self.source[cursor] in "\r\n":
                cursor += 1
        closer = "]" + "=" * level + "]"
        end = self.source.find(closer, cursor)
        if end < 0:
            self._fail(f"unfinished long string (missing {closer})", index)
        return self.source[cursor:end], end + len(closer)


# ---------------------------------------------------------------------------
# AST
# ---------------------------------------------------------------------------


@dataclass
class Node:
    line: int
    col: int


@dataclass
class Expr(Node):
    pass


@dataclass
class NilLit(Expr):
    pass


@dataclass
class TrueLit(Expr):
    pass


@dataclass
class FalseLit(Expr):
    pass


@dataclass
class NumberLit(Expr):
    value: Any = 0


@dataclass
class StringLit(Expr):
    value: str = ""


@dataclass
class Vararg(Expr):
    pass


@dataclass
class Name(Expr):
    name: str = ""


@dataclass
class Index(Expr):
    obj: Expr = field(default_factory=lambda: NilLit(0, 0))
    key: Expr = field(default_factory=lambda: NilLit(0, 0))


@dataclass
class FieldAccess(Expr):
    obj: Expr = field(default_factory=lambda: NilLit(0, 0))
    name: str = ""


@dataclass
class Paren(Expr):
    expr: Expr = field(default_factory=lambda: NilLit(0, 0))


@dataclass
class BinOp(Expr):
    op: str = ""
    left: Expr = field(default_factory=lambda: NilLit(0, 0))
    right: Expr = field(default_factory=lambda: NilLit(0, 0))


@dataclass
class UnOp(Expr):
    op: str = ""
    operand: Expr = field(default_factory=lambda: NilLit(0, 0))


@dataclass
class Call(Expr):
    func: Expr = field(default_factory=lambda: NilLit(0, 0))
    args: list[Expr] = field(default_factory=list)


@dataclass
class MethodCall(Expr):
    obj: Expr = field(default_factory=lambda: NilLit(0, 0))
    name: str = ""
    args: list[Expr] = field(default_factory=list)


@dataclass
class FunctionExpr(Expr):
    params: list[Name] = field(default_factory=list)
    vararg: bool = False
    body: "Block" = field(default_factory=lambda: Block(0, 0, [], None))


@dataclass
class TableField(Node):
    key: Optional[Expr] = None
    value: Expr = field(default_factory=lambda: NilLit(0, 0))
    kind: str = "pos"  # pos | named | expr


@dataclass
class Table(Expr):
    fields: list[TableField] = field(default_factory=list)


@dataclass
class Stmt(Node):
    pass


@dataclass
class Empty(Stmt):
    pass


@dataclass
class Local(Stmt):
    names: list[Name] = field(default_factory=list)
    exprs: list[Expr] = field(default_factory=list)
    attributes: list[Optional[str]] = field(default_factory=list)


@dataclass
class Assign(Stmt):
    targets: list[Expr] = field(default_factory=list)
    exprs: list[Expr] = field(default_factory=list)


@dataclass
class CallStmt(Stmt):
    call: Expr = field(default_factory=lambda: NilLit(0, 0))


@dataclass
class Do(Stmt):
    body: "Block" = field(default_factory=lambda: Block(0, 0, [], None))


@dataclass
class While(Stmt):
    cond: Expr = field(default_factory=lambda: NilLit(0, 0))
    body: "Block" = field(default_factory=lambda: Block(0, 0, [], None))


@dataclass
class Repeat(Stmt):
    body: "Block" = field(default_factory=lambda: Block(0, 0, [], None))
    cond: Expr = field(default_factory=lambda: NilLit(0, 0))


@dataclass
class If(Stmt):
    clauses: list[tuple[Expr, "Block"]] = field(default_factory=list)
    else_body: Optional["Block"] = None


@dataclass
class NumFor(Stmt):
    name: Name = field(default_factory=lambda: Name(0, 0, ""))
    start: Expr = field(default_factory=lambda: NilLit(0, 0))
    stop: Expr = field(default_factory=lambda: NilLit(0, 0))
    step: Optional[Expr] = None
    body: "Block" = field(default_factory=lambda: Block(0, 0, [], None))


@dataclass
class GenericFor(Stmt):
    names: list[Name] = field(default_factory=list)
    exprs: list[Expr] = field(default_factory=list)
    body: "Block" = field(default_factory=lambda: Block(0, 0, [], None))


@dataclass
class FunctionStmt(Stmt):
    target: Expr = field(default_factory=lambda: NilLit(0, 0))
    func: FunctionExpr = field(default_factory=lambda: FunctionExpr(0, 0))
    is_method: bool = False


@dataclass
class LocalFunction(Stmt):
    name: Name = field(default_factory=lambda: Name(0, 0, ""))
    func: FunctionExpr = field(default_factory=lambda: FunctionExpr(0, 0))


@dataclass
class Return(Stmt):
    exprs: list[Expr] = field(default_factory=list)


@dataclass
class Break(Stmt):
    pass


@dataclass
class Goto(Stmt):
    name: str = ""


@dataclass
class Label(Stmt):
    name: str = ""


@dataclass
class Block(Node):
    stats: list[Stmt] = field(default_factory=list)
    ret: Optional[Return] = None

    def all_stats(self) -> list[Stmt]:
        return list(self.stats) + ([self.ret] if self.ret is not None else [])


# ---------------------------------------------------------------------------
# Parser
# ---------------------------------------------------------------------------


_BINARY_PRECEDENCE = {
    "or": (1, 1),
    "and": (2, 2),
    "<": (3, 3),
    ">": (3, 3),
    "<=": (3, 3),
    ">=": (3, 3),
    "~=": (3, 3),
    "==": (3, 3),
    "|": (4, 4),
    "~": (5, 5),
    "&": (6, 6),
    "<<": (7, 7),
    ">>": (7, 7),
    "..": (9, 8),  # right associative
    "+": (10, 10),
    "-": (10, 10),
    "*": (11, 11),
    "/": (11, 11),
    "//": (11, 11),
    "%": (11, 11),
    "^": (14, 13),  # right associative, above unary
}
_UNARY_PRECEDENCE = 12


class Parser:
    def __init__(self, tokens: list[Token], path: Optional[str] = None) -> None:
        self.tokens = tokens
        self.path = path
        self.pos = 0

    # -- token helpers -------------------------------------------------
    def peek(self, offset: int = 0) -> Token:
        index = min(self.pos + offset, len(self.tokens) - 1)
        return self.tokens[index]

    def check(self, value: str) -> bool:
        token = self.peek()
        return token.kind in ("op", "keyword") and token.value == value

    def advance(self) -> Token:
        token = self.peek()
        if token.kind != "eof":
            self.pos += 1
        return token

    def accept(self, value: str) -> Optional[Token]:
        if self.check(value):
            return self.advance()
        return None

    def expect(self, value: str, what: Optional[str] = None) -> Token:
        token = self.peek()
        if not self.check(value):
            expected = what or f"'{value}'"
            found = "end of file" if token.kind == "eof" else repr(token.value)
            self.fail(f"expected {expected}, found {found}", token)
        return self.advance()

    def expect_name(self, what: str = "name") -> Token:
        token = self.peek()
        if token.kind != "name":
            found = "end of file" if token.kind == "eof" else repr(token.value)
            self.fail(f"expected {what}, found {found}", token)
        return self.advance()

    def expect_member_name(self, what: str = "name") -> Token:
        token = self.peek()
        if token.kind not in ("name", "keyword"):
            found = "end of file" if token.kind == "eof" else repr(token.value)
            self.fail(f"expected {what}, found {found}", token)
        return self.advance()

    def fail(self, message: str, token: Optional[Token] = None) -> None:
        token = token or self.peek()
        raise LuaSyntaxError(
            message, path=self.path, line=token.line, col=token.col
        )

    # -- blocks --------------------------------------------------------
    def parse_chunk(self) -> Block:
        body = self.parse_block({None})
        token = self.peek()
        if token.kind != "eof":
            self.fail(f"unexpected {token.value!r}", token)
        return body

    def parse_block(self, terminators: set[Optional[str]]) -> Block:
        token = self.peek()
        stats: list[Stmt] = []
        ret: Optional[Return] = None
        while True:
            current = self.peek()
            if current.kind == "eof" or (
                current.kind == "keyword" and current.value in terminators
            ):
                break
            if self.check("return"):
                ret = self.parse_return()
                self.accept(";")
                break
            stats.append(self.parse_statement())
        return Block(token.line, token.col, stats, ret)

    def parse_statement(self) -> Stmt:
        token = self.peek()
        if token.kind == "op" and token.value == ";":
            self.advance()
            return Empty(token.line, token.col)
        if token.kind == "op" and token.value == "::":
            self.advance()
            name = self.expect_name("label name")
            self.expect("::")
            return Label(token.line, token.col, name.value)
        if token.kind == "keyword":
            value = token.value
            if value == "break":
                self.advance()
                return Break(token.line, token.col)
            if value == "goto":
                self.advance()
                name = self.expect_name("label name")
                return Goto(token.line, token.col, name.value)
            if value == "do":
                self.advance()
                body = self.parse_block({"end"})
                self.expect("end")
                return Do(token.line, token.col, body)
            if value == "while":
                self.advance()
                cond = self.parse_expr()
                self.expect("do")
                body = self.parse_block({"end"})
                self.expect("end")
                return While(token.line, token.col, cond, body)
            if value == "repeat":
                self.advance()
                body = self.parse_block({"until"})
                self.expect("until")
                cond = self.parse_expr()
                return Repeat(token.line, token.col, body, cond)
            if value == "if":
                return self.parse_if()
            if value == "for":
                return self.parse_for()
            if value == "function":
                self.advance()
                return self.parse_function_statement(token)
            if value == "local":
                self.advance()
                return self.parse_local(token)
            if value == "return":
                # A return that is not last is a syntax error in Lua; the
                # block parser only calls this at top level, but keep it here
                # for a good diagnostic.
                return self.parse_return()
        # An expression statement must be a function call.
        start = self.peek()
        expr = self.parse_prefix_expression()
        if self.check("=") or self.check(","):
            targets = [expr]
            while self.accept(","):
                targets.append(self.parse_prefix_expression())
            self.expect("=")
            values = self.parse_expr_list()
            return Assign(start.line, start.col, targets, values)
        if not isinstance(expr, (Call, MethodCall)):
            self.fail("syntax error: expression is not a statement", start)
        return CallStmt(start.line, start.col, expr)

    def parse_return(self) -> Return:
        token = self.expect("return")
        exprs: list[Expr] = []
        if not (
            self.check("end")
            or self.check("else")
            or self.check("elseif")
            or self.check("until")
            or self.check(";")
            or self.peek().kind == "eof"
        ):
            exprs = self.parse_expr_list()
        return Return(token.line, token.col, exprs)

    def parse_if(self) -> If:
        token = self.expect("if")
        clauses: list[tuple[Expr, Block]] = []
        cond = self.parse_expr()
        self.expect("then")
        body = self.parse_block({"elseif", "else", "end"})
        clauses.append((cond, body))
        while self.accept("elseif"):
            cond = self.parse_expr()
            self.expect("then")
            body = self.parse_block({"elseif", "else", "end"})
            clauses.append((cond, body))
        else_body: Optional[Block] = None
        if self.accept("else"):
            else_body = self.parse_block({"end"})
        self.expect("end")
        return If(token.line, token.col, clauses, else_body)

    def parse_for(self) -> Stmt:
        token = self.expect("for")
        first = self.expect_name("loop variable")
        name = Name(first.line, first.col, first.value)
        if self.accept("="):
            start = self.parse_expr()
            self.expect(",")
            stop = self.parse_expr()
            step: Optional[Expr] = None
            if self.accept(","):
                step = self.parse_expr()
            self.expect("do")
            body = self.parse_block({"end"})
            self.expect("end")
            return NumFor(token.line, token.col, name, start, stop, step, body)
        names = [name]
        while self.accept(","):
            extra = self.expect_name("loop variable")
            names.append(Name(extra.line, extra.col, extra.value))
        self.expect("in")
        exprs = self.parse_expr_list()
        self.expect("do")
        body = self.parse_block({"end"})
        self.expect("end")
        return GenericFor(token.line, token.col, names, exprs, body)

    def parse_function_statement(self, token: Token) -> FunctionStmt:
        target = self.parse_function_name()
        is_method = False
        if isinstance(target, FieldAccess):
            # parse_function_name encodes ':' methods with a marker name.
            pass
        if isinstance(target, tuple):
            target, is_method = target
        func = self.parse_function_body()
        return FunctionStmt(token.line, token.col, target, func, is_method)

    def parse_function_name(self) -> Any:
        first = self.expect_name("function name")
        node: Expr = Name(first.line, first.col, first.value)
        while self.accept("."):
            part = self.expect_member_name("field name")
            node = FieldAccess(part.line, part.col, node, part.value)
        if self.accept(":"):
            part = self.expect_member_name("method name")
            node = FieldAccess(part.line, part.col, node, part.value)
            return node, True
        return node, False

    def parse_local(self, token: Token) -> Stmt:
        if self.accept("function"):
            name = self.expect_name("function name")
            func = self.parse_function_body()
            return LocalFunction(
                token.line, token.col, Name(name.line, name.col, name.value), func
            )
        names: list[Name] = []
        attributes: list[Optional[str]] = []
        while True:
            name = self.expect_name("local name")
            names.append(Name(name.line, name.col, name.value))
            attribute: Optional[str] = None
            if self.accept("<"):
                attr = self.expect_name("attribute name")
                if attr.value not in ("const", "close"):
                    self.fail(f"unknown local attribute '{attr.value}'", attr)
                self.expect(">")
                attribute = attr.value
            attributes.append(attribute)
            if not self.accept(","):
                break
        exprs: list[Expr] = []
        if self.accept("="):
            exprs = self.parse_expr_list()
        return Local(token.line, token.col, names, exprs, attributes)

    def parse_function_body(self) -> FunctionExpr:
        token = self.expect("(")
        params: list[Name] = []
        vararg = False
        if not self.check(")"):
            if self.accept("..."):
                vararg = True
            else:
                while True:
                    name = self.expect_name("parameter name")
                    params.append(Name(name.line, name.col, name.value))
                    if not self.accept(","):
                        break
                    if self.accept("..."):
                        vararg = True
                        break
        self.expect(")")
        body = self.parse_block({"end"})
        self.expect("end")
        return FunctionExpr(token.line, token.col, params, vararg, body)

    # -- expressions ---------------------------------------------------
    def parse_expr_list(self) -> list[Expr]:
        exprs = [self.parse_expr()]
        while self.accept(","):
            exprs.append(self.parse_expr())
        return exprs

    def parse_expr(self, limit: int = 0) -> Expr:
        token = self.peek()
        if token.kind == "keyword" and token.value == "not":
            self.advance()
            left: Expr = UnOp(
                token.line, token.col, "not", self.parse_expr(_UNARY_PRECEDENCE)
            )
        elif token.kind == "op" and token.value in ("-", "#", "~"):
            self.advance()
            left = UnOp(
                token.line,
                token.col,
                token.value,
                self.parse_expr(_UNARY_PRECEDENCE),
            )
        else:
            left = self.parse_simple_expr()
        while True:
            op_token = self.peek()
            if op_token.kind not in ("op", "keyword"):
                break
            op = op_token.value
            if op not in _BINARY_PRECEDENCE:
                break
            left_prec, right_prec = _BINARY_PRECEDENCE[op]
            if left_prec <= limit:
                break
            self.advance()
            right = self.parse_expr(right_prec)
            left = BinOp(op_token.line, op_token.col, op, left, right)
        return left

    def parse_simple_expr(self) -> Expr:
        token = self.peek()
        if token.kind == "keyword":
            if token.value == "nil":
                self.advance()
                return NilLit(token.line, token.col)
            if token.value == "true":
                self.advance()
                return TrueLit(token.line, token.col)
            if token.value == "false":
                self.advance()
                return FalseLit(token.line, token.col)
            if token.value == "function":
                self.advance()
                return self.parse_function_body()
            self.fail(f"unexpected {token.value!r}", token)
        if token.kind == "number":
            self.advance()
            return NumberLit(token.line, token.col, token.value)
        if token.kind == "string":
            self.advance()
            return StringLit(token.line, token.col, token.value)
        if token.kind == "op":
            if token.value == "...":
                self.advance()
                return Vararg(token.line, token.col)
            if token.value == "{":
                return self.parse_table()
        if token.kind == "name":
            return self.parse_prefix_expression()
        if token.kind == "op" and token.value == "(":
            return self.parse_prefix_expression()
        self.fail(f"unexpected {token.value!r}", token)

    def parse_prefix_expression(self) -> Expr:
        token = self.peek()
        if token.kind == "name":
            self.advance()
            expr: Expr = Name(token.line, token.col, token.value)
        elif self.check("("):
            self.advance()
            inner = self.parse_expr()
            self.expect(")")
            expr = Paren(token.line, token.col, inner)
        else:
            self.fail("unexpected symbol in expression", token)

        while True:
            if self.accept("."):
                name = self.expect_member_name("field name")
                expr = FieldAccess(name.line, name.col, expr, name.value)
            elif self.accept("["):
                key = self.parse_expr()
                self.expect("]")
                expr = Index(expr.line, expr.col, expr, key)
            elif self.accept(":"):
                name = self.expect_member_name("method name")
                args = self.parse_args()
                expr = MethodCall(expr.line, expr.col, expr, name.value, args)
                expr.line, expr.col = name.line, name.col
            elif self.check("(") or self.check("{") or self.peek().kind == "string":
                args = self.parse_args()
                expr = Call(expr.line, expr.col, expr, args)
            else:
                break
        return expr

    def parse_args(self) -> list[Expr]:
        if self.accept("("):
            if self.accept(")"):
                return []
            exprs = self.parse_expr_list()
            self.expect(")")
            return exprs
        if self.check("{"):
            return [self.parse_table()]
        token = self.peek()
        if token.kind == "string":
            self.advance()
            return [StringLit(token.line, token.col, token.value)]
        self.fail("expected function arguments", token)

    def parse_table(self) -> Table:
        token = self.expect("{")
        fields: list[TableField] = []
        while not self.check("}"):
            if self.check("["):
                open_token = self.advance()
                key = self.parse_expr()
                self.expect("]")
                self.expect("=")
                value = self.parse_expr()
                fields.append(TableField(open_token.line, open_token.col, key, value, "expr"))
            elif self.peek().kind == "name" and self.peek(1).kind == "op" and self.peek(1).value == "=":
                name = self.advance()
                self.advance()  # '='
                value = self.parse_expr()
                key = StringLit(name.line, name.col, name.value)
                fields.append(TableField(name.line, name.col, key, value, "named"))
            else:
                value = self.parse_expr()
                fields.append(TableField(value.line, value.col, None, value, "pos"))
            if not (self.accept(",") or self.accept(";")):
                break
        self.expect("}")
        return Table(token.line, token.col, fields)


def parse_lua(source: str, path: Optional[str] = None) -> Block:
    tokens = Lexer(source, path).tokenize()
    return Parser(tokens, path).parse_chunk()




# ---------------------------------------------------------------------------
# Constant evaluation and table views
# ---------------------------------------------------------------------------


def lua_truthy(value: Any) -> bool:
    return value is not None and value is not False


def lua_tostring_number(value: float | int) -> str:
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, int):
        return str(value)
    if value != value:
        return "nan"
    if value == float("inf"):
        return "inf"
    if value == float("-inf"):
        return "-inf"
    if value.is_integer() and abs(value) < 1e16:
        return str(int(value))
    return repr(value)


def lua_tostring(value: Any) -> str:
    if value is None:
        return "nil"
    if value is True:
        return "true"
    if value is False:
        return "false"
    if isinstance(value, (int, float)):
        return lua_tostring_number(value)
    if isinstance(value, str):
        return value
    raise ValueError(f"cannot convert {type(value).__name__} to string")


def lua_tonumber(value: Any) -> int | float:
    if isinstance(value, bool) or value is None:
        raise ValueError("not a number")
    if isinstance(value, (int, float)):
        return value
    if isinstance(value, str):
        text = value.strip()
        try:
            if text.lower().lstrip("+-").startswith("0x"):
                sign = -1 if text.startswith("-") else 1
                body = text.lstrip("+-")
                if "." in body or "p" in body.lower():
                    return sign * float.fromhex(body)
                return sign * int(body, 16)
            if re.fullmatch(r"[+-]?[0-9]+", text):
                return int(text)
            return float(text)
        except ValueError:
            raise ValueError(f"not a number: {value!r}") from None
    raise ValueError("not a number")


def _const_arith(op: str, left: Any, right: Any) -> Any:
    try:
        a = lua_tonumber(left)
        b = lua_tonumber(right)
    except ValueError:
        raise CompileError(f"constant arithmetic '{op}' needs numbers") from None
    if op == "+":
        return a + b
    if op == "-":
        return a - b
    if op == "*":
        return a * b
    if op == "/":
        if b == 0:
            raise CompileError("constant division by zero")
        return a / b
    if op == "//":
        if b == 0:
            raise CompileError("constant floor division by zero")
        return a // b
    if op == "%":
        if b == 0:
            raise CompileError("constant modulo by zero")
        return a % b
    if op == "^":
        return float(a) ** float(b)
    raise CompileError(f"unsupported constant operator '{op}'")


def _const_compare(op: str, left: Any, right: Any) -> bool:
    if (
        isinstance(left, (int, float))
        and not isinstance(left, bool)
        and isinstance(right, (int, float))
        and not isinstance(right, bool)
    ):
        a, b = left, right
    elif isinstance(left, str) and isinstance(right, str):
        a, b = left, right
    elif isinstance(left, bool) and isinstance(right, bool):
        a, b = left, right
    else:
        try:
            a = lua_tonumber(left)
            b = lua_tonumber(right)
        except ValueError:
            raise CompileError(
                f"cannot compare constants {left!r} and {right!r}"
            ) from None
    if op == "==":
        return a == b
    if op == "~=":
        return a != b
    if op == "<":
        return a < b
    if op == ">":
        return a > b
    if op == "<=":
        return a <= b
    if op == ">=":
        return a >= b
    raise CompileError(f"unsupported constant comparison '{op}'")


def const_value(expr: Expr, env: dict[str, Any], path: Optional[str] = None) -> Any:
    """Evaluate a literal-only expression.

    Raises :class:`CompileError` if the expression performs a call or uses a
    construct that is not a compile-time constant.
    """

    def fail(message: str) -> None:
        raise CompileError(message, path=path, line=expr.line, col=expr.col)

    if isinstance(expr, NilLit):
        return None
    if isinstance(expr, TrueLit):
        return True
    if isinstance(expr, FalseLit):
        return False
    if isinstance(expr, NumberLit):
        return expr.value
    if isinstance(expr, StringLit):
        return expr.value
    if isinstance(expr, Paren):
        return const_value(expr.expr, env, path)
    if isinstance(expr, Name):
        if expr.name in env:
            return env[expr.name]
        fail(f"unknown constant '{expr.name}'")
    if isinstance(expr, UnOp):
        if expr.op == "not":
            return not lua_truthy(const_value(expr.operand, env, path))
        if expr.op == "-":
            value = const_value(expr.operand, env, path)
            try:
                return -lua_tonumber(value)
            except ValueError:
                fail("unary '-' needs a number")
        if expr.op == "#":
            value = const_value(expr.operand, env, path)
            if not isinstance(value, (str, list, dict)):
                fail("'#' needs a string or table constant")
            return len(value)
        fail(f"unsupported unary operator '{expr.op}' in a constant")
    if isinstance(expr, BinOp):
        if expr.op == "and":
            left = const_value(expr.left, env, path)
            if not lua_truthy(left):
                return left
            return const_value(expr.right, env, path)
        if expr.op == "or":
            left = const_value(expr.left, env, path)
            if lua_truthy(left):
                return left
            return const_value(expr.right, env, path)
        if expr.op == "..":
            left = const_value(expr.left, env, path)
            right = const_value(expr.right, env, path)
            try:
                return lua_tostring(left) + lua_tostring(right)
            except ValueError:
                fail("'..' needs stringable constants")
        if expr.op in ("<", ">", "<=", ">=", "==", "~="):
            left = const_value(expr.left, env, path)
            right = const_value(expr.right, env, path)
            try:
                return _const_compare(expr.op, left, right)
            except CompileError as error:
                fail(error.message)
        if expr.op in ("+", "-", "*", "/", "//", "%", "^"):
            left = const_value(expr.left, env, path)
            right = const_value(expr.right, env, path)
            try:
                return _const_arith(expr.op, left, right)
            except CompileError as error:
                fail(error.message)
        fail(f"unsupported operator '{expr.op}' in a constant")
    if isinstance(expr, Table):
        entries: list[tuple[Any, Any]] = []
        position = 1
        has_named = False
        has_positional = False
        for table_field in expr.fields:
            if table_field.kind == "pos":
                has_positional = True
                value = const_value(table_field.value, env, path)
                entries.append((position, value))
                position += 1
            else:
                has_named = True
                if table_field.kind == "named":
                    key: Any = table_field.key.value  # type: ignore[union-attr]
                else:
                    key = const_value(table_field.key, env, path)  # type: ignore[arg-type]
                if isinstance(key, (list, dict)):
                    fail("table keys must be scalar constants")
                value = const_value(table_field.value, env, path)
                entries.append((key, value))
        if has_named and has_positional:
            fail("mixed array/keyed table constants are not supported")
        if has_named:
            result: Any = {}
            for key, value in entries:
                result[key] = value
            return result
        return [value for _, value in entries]
    if isinstance(expr, FieldAccess):
        obj = const_value(expr.obj, env, path)
        if isinstance(obj, dict) and expr.name in obj:
            return obj[expr.name]
        fail(f"unknown constant field '{expr.name}'")
    if isinstance(expr, Index):
        obj = const_value(expr.obj, env, path)
        key = const_value(expr.key, env, path)
        try:
            if isinstance(obj, dict):
                return obj[key]
            if isinstance(obj, list) and isinstance(key, int):
                return obj[key - 1]
        except (KeyError, IndexError):
            pass
        fail("constant index out of range")
    if isinstance(expr, Call):
        fail("function calls are not allowed in the project specification")
    if isinstance(expr, MethodCall):
        fail("method calls are not allowed in the project specification")
    if isinstance(expr, FunctionExpr):
        fail("function values are only allowed in script and procedure bodies")
    if isinstance(expr, Vararg):
        fail("'...' is not allowed in the project specification")
    fail("unsupported expression in the project specification")
    raise AssertionError("unreachable")


@dataclass
class TableView:
    node: Node
    entries: list[tuple[str, Any]]
    positional: list[Any]
    where: str
    is_const: bool = False

    def get(self, key: str) -> Optional[Any]:
        for entry_key, value in self.entries:
            if entry_key == key:
                return value
        return None

    def has(self, key: str) -> bool:
        return any(entry_key == key for entry_key, _ in self.entries)


def _value_of(entry: Any, env: dict[str, Any], path: Optional[str]) -> Any:
    if isinstance(entry, Node):
        return const_value(entry, env, path)  # type: ignore[arg-type]
    return entry


def _table_key(field: TableField, env: dict[str, Any], path: Optional[str]) -> str:
    if field.kind == "named":
        return field.key.value  # type: ignore[union-attr]
    key = const_value(field.key, env, path)  # type: ignore[arg-type]
    if not isinstance(key, str):
        raise CompileError(
            "table keys in the project specification must be strings",
            path=path,
            line=field.line,
            col=field.col,
        )
    return key


def as_table_view(
    node: Any, env: dict[str, Any], where: str, path: Optional[str]
) -> TableView:
    if isinstance(node, Table):
        entries: list[tuple[str, Any]] = []
        positional: list[Any] = []
        seen: set[str] = set()
        for table_field in node.fields:
            if table_field.kind == "pos":
                positional.append(table_field.value)
                continue
            key = _table_key(table_field, env, path)
            if key in seen:
                raise CompileError(
                    f"duplicate field '{key}' in {where}",
                    path=path,
                    line=table_field.line,
                    col=table_field.col,
                )
            seen.add(key)
            entries.append((key, table_field.value))
        return TableView(node, entries, positional, where)
    if isinstance(node, Name) and isinstance(env.get(node.name), dict):
        return TableView(
            node,
            list(env[node.name].items()),  # type: ignore[union-attr]
            [],
            where,
            is_const=True,
        )
    if isinstance(node, dict):
        return TableView(node, list(node.items()), [], where, is_const=True)
    raise CompileError(
        f"{where} must be a table",
        path=path,
        line=node.line,
        col=node.col,
    )


def as_sequence_view(
    node: Any, env: dict[str, Any], where: str, path: Optional[str]
) -> list[Any]:
    if isinstance(node, Table):
        if any(table_field.kind != "pos" for table_field in node.fields):
            first = next(
                table_field
                for table_field in node.fields
                if table_field.kind != "pos"
            )
            raise CompileError(
                f"{where} must be an array (positional entries only)",
                path=path,
                line=first.line,
                col=first.col,
            )
        return [table_field.value for table_field in node.fields]
    if isinstance(node, Name) and isinstance(env.get(node.name), list):
        return list(env[node.name])  # type: ignore[arg-type]
    if isinstance(node, list):
        return list(node)
    raise CompileError(
        f"{where} must be an array",
        path=path,
        line=node.line,
        col=node.col,
    )


def _int_value(entry: Any, env: dict[str, Any], path: Optional[str]) -> int:
    value = _value_of(entry, env, path)
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise CompileError("expected an integer value", path=path)
    if isinstance(value, float) and not value.is_integer():
        raise CompileError("expected an integer value", path=path)
    return int(value)


def _float_value(entry: Any, env: dict[str, Any], path: Optional[str]) -> float:
    value = _value_of(entry, env, path)
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise CompileError("expected a number", path=path)
    if isinstance(value, float) and (
        value != value or value in (float("inf"), float("-inf"))
    ):
        raise CompileError("number must be finite", path=path)
    return float(value)


def _bool_value(entry: Any, env: dict[str, Any], path: Optional[str]) -> bool:
    value = _value_of(entry, env, path)
    if isinstance(value, bool):
        return value
    if isinstance(value, (int, float)):
        return value != 0
    if isinstance(value, str):
        return value.lower() not in ("", "false", "0")
    raise CompileError("expected a boolean value", path=path)


def _str_value(entry: Any, env: dict[str, Any], path: Optional[str]) -> str:
    value = _value_of(entry, env, path)
    if isinstance(value, str):
        return value
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return lua_tostring_number(value)
    if value is None:
        return ""
    raise CompileError("expected a string value", path=path)


def _scalar_value(entry: Any, env: dict[str, Any], path: Optional[str]) -> Any:
    value = _value_of(entry, env, path)
    if value is None:
        return ""
    if isinstance(value, (str, bool, int)):
        return value
    if isinstance(value, float):
        if value != value or value in (float("inf"), float("-inf")):
            raise CompileError("variable/list values must be finite", path=path)
        return value
    raise CompileError(
        "variable/list values must be strings, numbers, or booleans", path=path
    )




# ---------------------------------------------------------------------------
# Project specification model
# ---------------------------------------------------------------------------


@dataclass
class VariableSpec:
    name: str
    value: Any
    id: str
    line: int = 0
    col: int = 0


@dataclass
class ListSpec:
    name: str
    items: list[Any]
    id: str
    line: int = 0
    col: int = 0


@dataclass
class CostumeSpec:
    name: str
    asset: str
    resolution: int = 1
    cx: float = 0
    cy: float = 0
    width: Optional[float] = None
    height: Optional[float] = None
    data_format: Optional[str] = None
    line: int = 0
    col: int = 0


@dataclass
class SoundSpec:
    name: str
    asset: str
    rate: Optional[int] = None
    sample_count: Optional[int] = None
    data_format: Optional[str] = None
    line: int = 0
    col: int = 0


@dataclass
class ParamSpec:
    name: str
    type: str
    default: str


@dataclass
class ProcedureSpec:
    key: str
    proccode: str
    params: list[ParamSpec]
    warp: bool
    body: FunctionExpr
    argument_ids: list[str]
    line: int = 0
    col: int = 0


@dataclass
class ScriptSpec:
    hat: str
    args: list[Expr]
    body: FunctionExpr
    line: int = 0
    col: int = 0


@dataclass
class TargetSpec:
    name: str
    is_stage: bool
    variables: dict[str, VariableSpec] = field(default_factory=dict)
    lists: dict[str, ListSpec] = field(default_factory=dict)
    costumes: list[CostumeSpec] = field(default_factory=list)
    sounds: list[SoundSpec] = field(default_factory=list)
    procedures: dict[str, ProcedureSpec] = field(default_factory=dict)
    scripts: list[ScriptSpec] = field(default_factory=list)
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
    line: int = 0
    col: int = 0


@dataclass
class ProjectSpec:
    name: str
    fps: int
    broadcasts: list[str]
    stage: TargetSpec
    sprites: list[TargetSpec]
    path: Optional[str] = None
    ids: "Ids" = field(default_factory=lambda: Ids())


@dataclass
class Ids:
    var_counter: int = 0
    list_counter: int = 0

    def variable(self) -> str:
        self.var_counter += 1
        return f"var_{self.var_counter}"

    def list(self) -> str:
        self.list_counter += 1
        return f"list_{self.list_counter}"


HAT_NAMES = {
    "when_green_flag",
    "when_key_pressed",
    "when_this_sprite_clicked",
    "when_stage_clicked",
    "when_broadcast",
    "when_backdrop_switches_to",
    "when_greater_than",
    "when_cloned",
}

HAT_OPCODES = {
    "when_green_flag": "event_whenflagclicked",
    "when_key_pressed": "event_whenkeypressed",
    "when_this_sprite_clicked": "event_whenthisspriteclicked",
    "when_stage_clicked": "event_whenstageclicked",
    "when_broadcast": "event_whenbroadcastreceived",
    "when_backdrop_switches_to": "event_whenbackdropswitchesto",
    "when_greater_than": "event_whengreaterthan",
    "when_cloned": "control_start_as_clone",
}

ROTATION_STYLES = {
    "all around": "all around",
    "left-right": "left-right",
    "left right": "left-right",
    "don't rotate": "don't rotate",
    "dont rotate": "don't rotate",
    "do not rotate": "don't rotate",
}

PROCEDURE_PARAM_TYPES = {"number", "boolean"}


def _is_require_scratch(expr: Any) -> bool:
    return (
        isinstance(expr, Call)
        and isinstance(expr.func, Name)
        and expr.func.name == "require"
        and len(expr.args) == 1
        and isinstance(expr.args[0], StringLit)
        and expr.args[0].value == "scratch"
    )


def _module_name(expr: Any) -> Optional[str]:
    """The module name of a `require("...")` call, or None."""

    if isinstance(expr, Paren):
        return _module_name(expr.expr)
    if (
        isinstance(expr, Call)
        and isinstance(expr.func, Name)
        and expr.func.name == "require"
        and len(expr.args) == 1
        and isinstance(expr.args[0], StringLit)
    ):
        return expr.args[0].value
    return None


def _module_path(root: str, name: str) -> str:
    return os.path.join(root, *name.split(".")) + ".lua"


def _collect_helpers(
    block: Block, root: Optional[str], path: Optional[str], stack: tuple[str, ...]
) -> dict[str, FunctionExpr]:
    """Top-level `local NAME = require("module")` bindings that return functions.

    A script too long for one file is emitted as a hat that calls `part_N`,
    with each part a module returning a function; inlining them here keeps the
    reverse compiler seeing one ordinary script body.
    """

    helpers: dict[str, FunctionExpr] = {}
    for stmt in block.stats:
        if not isinstance(stmt, Local) or len(stmt.names) != 1 or len(stmt.exprs) != 1:
            continue
        module = _module_name(stmt.exprs[0])
        if module is None or module == "scratch":
            continue
        resolved = _load_module(root, module, stmt, path, stack)
        if isinstance(resolved, FunctionExpr):
            helpers[stmt.names[0].name] = resolved
    return helpers


def _inline_block(block: Block, helpers: dict[str, FunctionExpr]) -> Block:
    stats: list[Stmt] = []
    for stmt in block.stats:
        if isinstance(stmt, CallStmt) and isinstance(stmt.call, Call):
            call = stmt.call
            if isinstance(call.func, Name) and call.func.name in helpers:
                stats.extend(_inline_block(helpers[call.func.name].body, helpers).stats)
                continue
        stats.append(stmt)
    block.stats = stats
    return block


def _inline_helpers(node: Any, helpers: dict[str, FunctionExpr]) -> Any:
    if isinstance(node, FunctionExpr):
        node.body = _inline_block(node.body, helpers)
        return node
    if isinstance(node, Table):
        for entry in node.fields:
            entry.value = _inline_helpers(entry.value, helpers)
        return node
    if isinstance(node, Call):
        node.args = [_inline_helpers(arg, helpers) for arg in node.args]
        return node
    return node


def _load_module(
    root: Optional[str], name: str, node: Node, path: Optional[str], stack: tuple[str, ...]
) -> Expr:
    """Parse a project module and return its `return` expression."""

    if root is None:
        raise CompileError(
            f"cannot resolve require('{name}') without a project file path",
            path=path,
            line=node.line,
            col=node.col,
        )
    if name in stack:
        raise CompileError(
            f"circular require of '{name}'",
            path=path,
            line=node.line,
            col=node.col,
        )
    file_path = _module_path(root, name)
    if not os.path.isfile(file_path):
        raise CompileError(
            f"cannot find module '{name}' (expected {file_path})",
            path=path,
            line=node.line,
            col=node.col,
        )
    with open(file_path, "r", encoding="utf-8") as handle:
        text = handle.read()
    block = parse_lua(text.lstrip("\ufeff"), file_path)
    if block.ret is None or len(block.ret.exprs) != 1:
        raise CompileError(
            "a project module must end with exactly one `return` value",
            path=file_path,
            line=block.line,
            col=block.col,
        )
    resolved = _resolve_expr(block.ret.exprs[0], root, file_path, stack + (name,))
    helpers = _collect_helpers(block, root, file_path, stack + (name,))
    if helpers:
        resolved = _inline_helpers(resolved, helpers)
    return resolved


def _combine_modules(
    kind: str,
    table: Table,
    node: Node,
    root: Optional[str],
    path: Optional[str],
    stack: tuple[str, ...],
) -> Table:
    """Flatten `scratch.scripts{...}` (a list) or `scratch.merge{...}` (a map)."""

    fields: list[TableField] = []
    for entry in table.fields:
        module: Optional[str] = None
        if entry.kind == "pos":
            if isinstance(entry.value, StringLit):
                module = entry.value.value
            else:
                module = _module_name(entry.value)
        if module is None:
            raise CompileError(
                f"scratch.{kind} takes a list of module names",
                path=path,
                line=entry.line,
                col=entry.col,
            )
        resolved = _load_module(root, module, entry, path, stack)
        if not isinstance(resolved, Table):
            raise CompileError(
                f"module '{module}' must return a table",
                path=path,
                line=entry.line,
                col=entry.col,
            )
        for inner in resolved.fields:
            if kind == "scripts":
                if inner.kind != "pos":
                    raise CompileError(
                        f"script module '{module}' must return a list of scripts",
                        path=path,
                        line=inner.line,
                        col=inner.col,
                    )
            elif inner.kind == "pos":
                raise CompileError(
                    f"merge module '{module}' must return a keyed table",
                    path=path,
                    line=inner.line,
                    col=inner.col,
                )
            fields.append(inner)
    return Table(node.line, node.col, fields)


def _resolve_expr(
    expr: Any, root: Optional[str], path: Optional[str], stack: tuple[str, ...]
) -> Any:
    if isinstance(expr, Paren):
        return _resolve_expr(expr.expr, root, path, stack)
    name = _module_name(expr)
    if name is not None:
        return _load_module(root, name, expr, path, stack)
    if (
        isinstance(expr, Call)
        and isinstance(expr.func, FieldAccess)
        and isinstance(expr.func.obj, Name)
        and expr.func.obj.name == "scratch"
        and expr.func.name in ("scripts", "merge")
        and len(expr.args) == 1
        and isinstance(expr.args[0], Table)
    ):
        return _combine_modules(expr.func.name, expr.args[0], expr, root, path, stack)
    if isinstance(expr, Table):
        return Table(
            expr.line,
            expr.col,
            [
                TableField(
                    field.line,
                    field.col,
                    field.key,
                    _resolve_expr(field.value, root, path, stack),
                    field.kind,
                )
                for field in expr.fields
            ],
        )
    return expr


def resolve_project_modules(table: Table, path: Optional[str]) -> Table:
    """Follow `require` of project-local modules so the compiler sees one table.

    A decompiled project is split across `stage.lua`, `sprites/<name>.lua` and
    `sprites/<name>/<group>.lua`; `project.lua` assembles them with `require`,
    and split targets assemble their scripts with `scratch.scripts{...}`.
    """

    root = os.path.dirname(os.path.abspath(path)) if path else None
    return _resolve_expr(table, root, path, ())


def read_project_table(
    block: Block, path: Optional[str] = None
) -> tuple[Table, dict[str, Any]]:
    """Walk the top-level chunk and return the project table plus constants."""

    env: dict[str, Any] = {}
    scratch_defined = False
    seen_statement = False

    def fail(node: Node, message: str) -> None:
        raise CompileError(message, path=path, line=node.line, col=node.col)

    for stmt in block.stats:
        if isinstance(stmt, Empty):
            continue
        if isinstance(stmt, Local):
            if (
                not scratch_defined
                and len(stmt.names) == 1
                and stmt.names[0].name == "scratch"
                and len(stmt.exprs) == 1
                and _is_require_scratch(stmt.exprs[0])
            ):
                if seen_statement:
                    fail(
                        stmt,
                        "the first statement must be "
                        "local scratch = require('scratch')",
                    )
                scratch_defined = True
                seen_statement = True
                continue
            if not scratch_defined:
                fail(
                    stmt,
                    "the file must start with local scratch = require('scratch')",
                )
            seen_statement = True
            if len(stmt.exprs) > len(stmt.names):
                fail(stmt, "too many values in local declaration")
            for index, name in enumerate(stmt.names):
                try:
                    if index < len(stmt.exprs):
                        env[name.name] = const_value(stmt.exprs[index], env, path)
                    else:
                        env[name.name] = None
                except CompileError as error:
                    fail(name, f"top-level local '{name.name}': {error.message}")
            continue
        if isinstance(stmt, Assign):
            if not scratch_defined:
                fail(
                    stmt,
                    "the file must start with local scratch = require('scratch')",
                )
            seen_statement = True
            if len(stmt.targets) != 1 or not isinstance(stmt.targets[0], Name):
                fail(stmt, "top-level assignments must assign one plain name")
            if len(stmt.exprs) != 1:
                fail(stmt, "top-level assignments must have one value")
            name = stmt.targets[0].name
            try:
                env[name] = const_value(stmt.exprs[0], env, path)
            except CompileError as error:
                fail(stmt, f"top-level constant '{name}': {error.message}")
            continue
        fail(
            stmt,
            "unsupported top-level statement in a project specification "
            "(only local constants and constant assignments are allowed)",
        )

    if not scratch_defined:
        raise CompileError(
            "missing local scratch = require('scratch')",
            path=path,
            line=block.line,
            col=block.col,
        )
    if block.ret is None:
        raise CompileError(
            "missing return scratch.project{...}",
            path=path,
            line=block.line,
            col=block.col,
        )
    ret = block.ret
    if len(ret.exprs) != 1:
        raise CompileError(
            "the project return must have exactly one value",
            path=path,
            line=ret.line,
            col=ret.col,
        )
    expr = ret.exprs[0]
    if not (
        isinstance(expr, Call)
        and isinstance(expr.func, FieldAccess)
        and isinstance(expr.func.obj, Name)
        and expr.func.obj.name == "scratch"
        and expr.func.name == "project"
        and len(expr.args) == 1
        and isinstance(expr.args[0], Table)
    ):
        raise CompileError(
            "expected return scratch.project{...}",
            path=path,
            line=ret.line,
            col=ret.col,
        )
    return expr.args[0], env


def _node_of(entry: Any, fallback: Node) -> Node:
    return entry if isinstance(entry, Node) else fallback


def _check_keys(view: TableView, allowed: set[str], path: Optional[str]) -> None:
    for key, entry in view.entries:
        if key not in allowed:
            node = _node_of(entry, view.node)
            raise CompileError(
                f"unknown field '{key}' in {view.where}",
                path=path,
                line=node.line,
                col=node.col,
            )


def _parse_variables(
    node: Any, env: dict[str, Any], path: Optional[str], ids: Ids
) -> dict[str, VariableSpec]:
    view = as_table_view(node, env, "variables", path)
    if view.positional:
        item = view.positional[0]
        raise CompileError(
            "variables must be a keyed table",
            path=path,
            line=item.line,
            col=item.col,
        )
    result: dict[str, VariableSpec] = {}
    for name, entry in view.entries:
        if name == "":
            raise CompileError(
                "variable names must not be empty",
                path=path,
                line=view.node.line,
                col=view.node.col,
            )
        value = _scalar_value(entry, env, path)
        result[name] = VariableSpec(name, value, ids.variable())
    return result


def _parse_lists(
    node: Any, env: dict[str, Any], path: Optional[str], ids: Ids
) -> dict[str, ListSpec]:
    view = as_table_view(node, env, "lists", path)
    if view.positional:
        item = view.positional[0]
        raise CompileError(
            "lists must be a keyed table",
            path=path,
            line=item.line,
            col=item.col,
        )
    result: dict[str, ListSpec] = {}
    for name, entry in view.entries:
        if name == "":
            raise CompileError(
                "list names must not be empty",
                path=path,
                line=view.node.line,
                col=view.node.col,
            )
        items = as_sequence_view(entry, env, f"list '{name}'", path)
        values = [_scalar_value(item, env, path) for item in items]
        result[name] = ListSpec(name, values, ids.list())
    return result


def _parse_costumes(
    node: Any, env: dict[str, Any], path: Optional[str]
) -> list[CostumeSpec]:
    items = as_sequence_view(node, env, "costumes", path)
    result: list[CostumeSpec] = []
    for index, item in enumerate(items, start=1):
        view = as_table_view(item, env, f"costume {index}", path)
        _check_keys(
            view,
            {"name", "asset", "resolution", "cx", "cy", "w", "h", "data_format", "format"},
            path,
        )
        name_entry = view.get("name")
        asset_entry = view.get("asset")
        name = (
            _str_value(name_entry, env, path)
            if name_entry is not None
            else f"costume{index}"
        )
        asset = (
            _str_value(asset_entry, env, path) if asset_entry is not None else ""
        )
        resolution_entry = view.get("resolution")
        resolution = (
            _int_value(resolution_entry, env, path)
            if resolution_entry is not None
            else 1
        )
        if resolution <= 0:
            raise CompileError(
                f"costume '{name}' resolution must be positive",
                path=path,
                line=view.node.line,
                col=view.node.col,
            )
        cx_entry = view.get("cx")
        cy_entry = view.get("cy")
        w_entry = view.get("w")
        h_entry = view.get("h")
        fmt_entry = view.get("data_format")
        if fmt_entry is None:
            fmt_entry = view.get("format")
        result.append(
            CostumeSpec(
                name=name,
                asset=asset,
                resolution=resolution,
                cx=_float_value(cx_entry, env, path) if cx_entry is not None else 0,
                cy=_float_value(cy_entry, env, path) if cy_entry is not None else 0,
                width=_float_value(w_entry, env, path) if w_entry is not None else None,
                height=_float_value(h_entry, env, path) if h_entry is not None else None,
                data_format=(
                    _str_value(fmt_entry, env, path).lower().lstrip(".")
                    if fmt_entry is not None
                    else None
                ),
                line=view.node.line,
                col=view.node.col,
            )
        )
    return result


def _parse_sounds(
    node: Any, env: dict[str, Any], path: Optional[str]
) -> list[SoundSpec]:
    items = as_sequence_view(node, env, "sounds", path)
    result: list[SoundSpec] = []
    for index, item in enumerate(items, start=1):
        view = as_table_view(item, env, f"sound {index}", path)
        _check_keys(
            view,
            {"name", "asset", "rate", "sample_count", "samples", "data_format", "format"},
            path,
        )
        name_entry = view.get("name")
        asset_entry = view.get("asset")
        name = (
            _str_value(name_entry, env, path)
            if name_entry is not None
            else f"sound{index}"
        )
        asset = (
            _str_value(asset_entry, env, path) if asset_entry is not None else ""
        )
        rate_entry = view.get("rate")
        count_entry = view.get("sample_count")
        if count_entry is None:
            count_entry = view.get("samples")
        fmt_entry = view.get("data_format")
        if fmt_entry is None:
            fmt_entry = view.get("format")
        result.append(
            SoundSpec(
                name=name,
                asset=asset,
                rate=_int_value(rate_entry, env, path) if rate_entry is not None else None,
                sample_count=(
                    _int_value(count_entry, env, path)
                    if count_entry is not None
                    else None
                ),
                data_format=(
                    _str_value(fmt_entry, env, path).lower().lstrip(".")
                    if fmt_entry is not None
                    else None
                ),
                line=view.node.line,
                col=view.node.col,
            )
        )
    return result


def _placeholders(proccode: str) -> list[str]:
    return re.findall(r"%(s|b)", proccode)


def _param_default_string(value: Any) -> str:
    if value is None:
        return ""
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return lua_tostring_number(value)
    if isinstance(value, str):
        return value
    raise CompileError("procedure parameter defaults must be scalar")


def _parse_procedures(
    node: Any, env: dict[str, Any], path: Optional[str]
) -> dict[str, ProcedureSpec]:
    view = as_table_view(node, env, "procedures", path)
    if view.positional:
        item = view.positional[0]
        raise CompileError(
            "procedures must be a keyed table",
            path=path,
            line=item.line,
            col=item.col,
        )
    result: dict[str, ProcedureSpec] = {}
    used_proccodes: set[str] = set()
    for key, entry in view.entries:
        proc_view = as_table_view(entry, env, f"procedure '{key}'", path)
        _check_keys(proc_view, {"proccode", "params", "warp", "body"}, path)
        proccode_entry = proc_view.get("proccode")
        body_entry = proc_view.get("body")
        if proccode_entry is None:
            raise CompileError(
                f"procedure '{key}' is missing 'proccode'",
                path=path,
                line=proc_view.node.line,
                col=proc_view.node.col,
            )
        proccode = _str_value(proccode_entry, env, path)
        if not isinstance(body_entry, FunctionExpr):
            node_for_error = _node_of(body_entry, proc_view.node)
            raise CompileError(
                f"procedure '{key}' body must be a function expression",
                path=path,
                line=node_for_error.line,
                col=node_for_error.col,
            )
        body: FunctionExpr = body_entry
        if body.vararg:
            raise CompileError(
                f"procedure '{key}' must not use '...'; Scratch custom blocks "
                "have fixed parameters",
                path=path,
                line=body.line,
                col=body.col,
            )
        params_entries: list[Any] = []
        if proc_view.has("params"):
            params_entries = as_sequence_view(
                proc_view.get("params"), env, f"params of procedure '{key}'", path
            )
        params: list[ParamSpec] = []
        for index, param_entry in enumerate(params_entries, start=1):
            param_view = as_table_view(
                param_entry, env, f"parameter {index} of procedure '{key}'", path
            )
            _check_keys(param_view, {"name", "type", "default"}, path)
            name_entry = param_view.get("name")
            if name_entry is None:
                raise CompileError(
                    f"parameter {index} of procedure '{key}' is missing 'name'",
                    path=path,
                    line=param_view.node.line,
                    col=param_view.node.col,
                )
            param_name = _str_value(name_entry, env, path)
            type_entry = param_view.get("type")
            param_type = (
                _str_value(type_entry, env, path)
                if type_entry is not None
                else "number"
            )
            if param_type not in PROCEDURE_PARAM_TYPES:
                raise CompileError(
                    f"parameter '{param_name}' has unsupported type "
                    f"'{param_type}' (expected 'number' or 'boolean')",
                    path=path,
                    line=param_view.node.line,
                    col=param_view.node.col,
                )
            default_entry = param_view.get("default")
            if default_entry is None:
                default = ""
            else:
                default = _param_default_string(_value_of(default_entry, env, path))
            params.append(ParamSpec(param_name, param_type, default))

        placeholders = _placeholders(proccode)
        if len(placeholders) != len(params):
            raise CompileError(
                f"procedure '{key}' proccode has {len(placeholders)} "
                f"placeholder(s) but {len(params)} parameter(s)",
                path=path,
                line=body.line,
                col=body.col,
            )
        for placeholder, param in zip(placeholders, params):
            if placeholder == "b" and param.type != "boolean":
                raise CompileError(
                    f"procedure '{key}' parameter '{param.name}' is used as %b "
                    "but has type 'number'",
                    path=path,
                    line=body.line,
                    col=body.col,
                )
            if placeholder == "s" and param.type != "number":
                raise CompileError(
                    f"procedure '{key}' parameter '{param.name}' is used as %s "
                    "but has type 'boolean'",
                    path=path,
                    line=body.line,
                    col=body.col,
                )
        # Body parameter names are not necessarily the Scratch parameter
        # names: the decompiler sanitises invalid Lua identifiers ("stop?"
        # becomes "stop").  Bind them positionally after the optional target.
        body_params = body.params
        target_offset = 0
        if len(body_params) == len(params) + 1:
            target_offset = 1
        elif len(body_params) <= len(params):
            if body_params and body_params[0].name in ("self", "stage"):
                target_offset = 1
        else:
            raise CompileError(
                f"procedure '{key}' body takes too many parameters: "
                f"{len(body_params)} (params lists {len(params)})",
                path=path,
                line=body.line,
                col=body.col,
            )
        if len(body_params) - target_offset > len(params):
            raise CompileError(
                f"procedure '{key}' body takes {len(body_params) - target_offset} "
                f"parameter(s) after self but params lists {len(params)}",
                path=path,
                line=body.line,
                col=body.col,
            )
        for body_param, spec_param in zip(
            body_params[target_offset:], params
        ):
            # Names may differ (sanitised); positional binding is authoritative.
            pass

        warp_entry = proc_view.get("warp")
        warp = _bool_value(warp_entry, env, path) if warp_entry is not None else False

        # Scratch resolves custom blocks by proccode, so two different keys
        # with the same proccode cannot coexist.  Give the later one a stable
        # suffix instead of silently losing one of the definitions.
        unique = proccode
        suffix = 2
        while unique in used_proccodes:
            unique = f"{proccode} ({suffix})"
            suffix += 1
        used_proccodes.add(unique)

        result[key] = ProcedureSpec(
            key=key,
            proccode=unique,
            params=params,
            warp=warp,
            body=body,
            argument_ids=[f"argid_{i}" for i in range(1, len(params) + 1)],
            line=proc_view.node.line,
            col=proc_view.node.col,
        )
    return result


def _parse_scripts(
    node: Any,
    env: dict[str, Any],
    path: Optional[str],
    target: TargetSpec,
) -> list[ScriptSpec]:
    items = as_sequence_view(node, env, "scripts", path)
    result: list[ScriptSpec] = []
    for index, item in enumerate(items, start=1):
        if not (
            isinstance(item, Call)
            and isinstance(item.func, FieldAccess)
            and isinstance(item.func.obj, Name)
            and item.func.obj.name == "scratch"
        ):
            node_for_error = _node_of(item, target)
            raise CompileError(
                f"script {index} must be a scratch hat call such as "
                "scratch.when_green_flag(function() ... end)",
                path=path,
                line=node_for_error.line,
                col=node_for_error.col,
            )
        hat = item.func.name
        if hat not in HAT_NAMES:
            raise CompileError(
                f"script {index}: '{hat}' is not a supported hat "
                f"(supported: {', '.join(sorted(HAT_NAMES))})",
                path=path,
                line=item.line,
                col=item.col,
            )
        if not item.args or not isinstance(item.args[-1], FunctionExpr):
            raise CompileError(
                f"script {index}: scratch.{hat} must end with a function body",
                path=path,
                line=item.line,
                col=item.col,
            )
        body: FunctionExpr = item.args[-1]
        if len(body.params) > 1 or body.vararg:
            raise CompileError(
                f"script {index}: script bodies take at most one parameter "
                "(the target object)",
                path=path,
                line=body.line,
                col=body.col,
            )
        expected = 1
        if hat in ("when_key_pressed", "when_broadcast", "when_backdrop_switches_to"):
            expected = 2
        elif hat == "when_greater_than":
            expected = 3
        if len(item.args) != expected:
            raise CompileError(
                f"script {index}: scratch.{hat} takes {expected - 1} "
                f"argument(s) plus a body, got {len(item.args) - 1}",
                path=path,
                line=item.line,
                col=item.col,
            )
        hat_args = item.args[:-1]
        if hat == "when_stage_clicked" and not target.is_stage:
            raise CompileError(
                "when_stage_clicked may only be used on the stage",
                path=path,
                line=item.line,
                col=item.col,
            )
        if hat == "when_this_sprite_clicked" and target.is_stage:
            raise CompileError(
                "when_this_sprite_clicked may not be used on the stage",
                path=path,
                line=item.line,
                col=item.col,
            )
        if hat == "when_cloned" and target.is_stage:
            raise CompileError(
                "when_cloned may not be used on the stage",
                path=path,
                line=item.line,
                col=item.col,
            )
        result.append(
            ScriptSpec(hat, hat_args, body, line=item.line, col=item.col)
        )
    return result


_STAGE_KEYS = {
    "name",
    "costumes",
    "sounds",
    "variables",
    "lists",
    "scripts",
    "procedures",
    "volume",
    "tempo",
    "current_costume",
}

_SPRITE_KEYS = {
    "name",
    "x",
    "y",
    "direction",
    "size",
    "visible",
    "draggable",
    "rotation_style",
    "layer_order",
    "current_costume",
    "volume",
    "costumes",
    "sounds",
    "variables",
    "lists",
    "scripts",
    "procedures",
}


def _parse_stage(
    table: Table, env: dict[str, Any], path: Optional[str], ids: Ids
) -> TargetSpec:
    view = as_table_view(table, env, "stage", path)
    _check_keys(view, _STAGE_KEYS, path)
    target = TargetSpec(name="Stage", is_stage=True, line=table.line, col=table.col)
    name_entry = view.get("name")
    if name_entry is not None:
        name = _str_value(name_entry, env, path)
        if name != "Stage":
            raise CompileError(
                "the stage name must be 'Stage'",
                path=path,
                line=table.line,
                col=table.col,
            )
    if view.has("variables"):
        target.variables = _parse_variables(
            view.get("variables"), env, path, ids
        )
    if view.has("lists"):
        target.lists = _parse_lists(view.get("lists"), env, path, ids)
    if view.has("costumes"):
        target.costumes = _parse_costumes(view.get("costumes"), env, path)
    if view.has("sounds"):
        target.sounds = _parse_sounds(view.get("sounds"), env, path)
    if view.has("procedures"):
        target.procedures = _parse_procedures(view.get("procedures"), env, path)
    if view.has("scripts"):
        target.scripts = _parse_scripts(view.get("scripts"), env, path, target)
    if view.has("volume"):
        target.volume = _float_value(view.get("volume"), env, path)
    if view.has("tempo"):
        target.tempo = _float_value(view.get("tempo"), env, path)
    if view.has("current_costume"):
        target.current_costume = _int_value(
            view.get("current_costume"), env, path
        )
    return target


def _parse_sprite(
    table: Table,
    env: dict[str, Any],
    path: Optional[str],
    ids: Ids,
    index: int,
) -> TargetSpec:
    view = as_table_view(table, env, f"sprite {index}", path)
    _check_keys(view, _SPRITE_KEYS, path)
    name_entry = view.get("name")
    if name_entry is None:
        raise CompileError(
            f"sprite {index} is missing 'name'",
            path=path,
            line=table.line,
            col=table.col,
        )
    name = _str_value(name_entry, env, path)
    if not name:
        raise CompileError(
            f"sprite {index} has an empty name",
            path=path,
            line=table.line,
            col=table.col,
        )
    if name == "_stage_":
        raise CompileError(
            "sprite name '_stage_' is reserved",
            path=path,
            line=table.line,
            col=table.col,
        )
    target = TargetSpec(
        name=name,
        is_stage=False,
        layer_order=index,
        line=table.line,
        col=table.col,
    )
    if view.has("x"):
        target.x = _float_value(view.get("x"), env, path)
    if view.has("y"):
        target.y = _float_value(view.get("y"), env, path)
    if view.has("direction"):
        target.direction = _float_value(view.get("direction"), env, path)
    if view.has("size"):
        target.size = _float_value(view.get("size"), env, path)
    if view.has("visible"):
        target.visible = _bool_value(view.get("visible"), env, path)
    if view.has("draggable"):
        target.draggable = _bool_value(view.get("draggable"), env, path)
    if view.has("rotation_style"):
        style = _str_value(view.get("rotation_style"), env, path)
        if style not in ROTATION_STYLES:
            raise CompileError(
                f"unsupported rotation_style '{style}' "
                "(expected 'all around', 'left-right', or \"don't rotate\")",
                path=path,
                line=table.line,
                col=table.col,
            )
        target.rotation_style = ROTATION_STYLES[style]
    if view.has("layer_order"):
        target.layer_order = _int_value(view.get("layer_order"), env, path)
    if view.has("current_costume"):
        target.current_costume = _int_value(
            view.get("current_costume"), env, path
        )
    if view.has("volume"):
        target.volume = _float_value(view.get("volume"), env, path)
    if view.has("variables"):
        target.variables = _parse_variables(
            view.get("variables"), env, path, ids
        )
    if view.has("lists"):
        target.lists = _parse_lists(view.get("lists"), env, path, ids)
    if view.has("costumes"):
        target.costumes = _parse_costumes(view.get("costumes"), env, path)
    if view.has("sounds"):
        target.sounds = _parse_sounds(view.get("sounds"), env, path)
    if view.has("procedures"):
        target.procedures = _parse_procedures(view.get("procedures"), env, path)
    if view.has("scripts"):
        target.scripts = _parse_scripts(view.get("scripts"), env, path, target)
    return target


def parse_project_spec(
    table: Table, env: dict[str, Any], path: Optional[str]
) -> ProjectSpec:
    view = as_table_view(table, env, "project", path)
    _check_keys(view, {"name", "fps", "broadcasts", "stage", "sprites"}, path)
    ids = Ids()
    name = "Scratch Project"
    if view.has("name"):
        name = _str_value(view.get("name"), env, path)
    fps = 30
    if view.has("fps"):
        fps = _int_value(view.get("fps"), env, path)
        if fps not in (30, 60):
            raise CompileError(
                "fps must be 30 or 60",
                path=path,
                line=view.node.line,
                col=view.node.col,
            )
    broadcasts: list[str] = []
    if view.has("broadcasts"):
        entries = as_sequence_view(
            view.get("broadcasts"), env, "broadcasts", path
        )
        seen: dict[str, str] = {}
        for entry in entries:
            value = _str_value(entry, env, path)
            lower = value.lower()
            if lower in seen:
                continue
            seen[lower] = value
            broadcasts.append(value)
    stage_entry = view.get("stage")
    if stage_entry is None:
        raise CompileError(
            "project is missing 'stage'",
            path=path,
            line=table.line,
            col=table.col,
        )
    stage_table = stage_entry if isinstance(stage_entry, Table) else None
    if stage_table is None:
        raise CompileError(
            "stage must be a table literal",
            path=path,
            line=table.line,
            col=table.col,
        )
    stage = _parse_stage(stage_table, env, path, ids)
    sprites: list[TargetSpec] = []
    if view.has("sprites"):
        sprite_entries = as_sequence_view(
            view.get("sprites"), env, "sprites", path
        )
        seen_names: dict[str, int] = {}
        for index, entry in enumerate(sprite_entries, start=1):
            sprite_table = entry if isinstance(entry, Table) else None
            if sprite_table is None:
                node = _node_of(entry, table)
                raise CompileError(
                    f"sprite {index} must be a table literal",
                    path=path,
                    line=node.line,
                    col=node.col,
                )
            sprite = _parse_sprite(sprite_table, env, path, ids, index)
            lower = sprite.name.lower()
            if lower in seen_names:
                raise CompileError(
                    f"duplicate sprite name '{sprite.name}'",
                    path=path,
                    line=sprite.line,
                    col=sprite.col,
                )
            seen_names[lower] = index
            sprites.append(sprite)
    return ProjectSpec(name, fps, broadcasts, stage, sprites, path=path, ids=ids)


# ---------------------------------------------------------------------------
# Scratch block graph construction
# ---------------------------------------------------------------------------


@dataclass
class Ref:
    kind: str  # prim | block | var | list | target | listobj
    value: Any = None
    type: int = 10
    block_id: str = ""
    name: str = ""
    id: str = ""
    target_name: str = ""
    target_spec: Optional[TargetSpec] = None
    is_self: bool = False
    list_binding: Any = None


@dataclass
class VarBinding:
    name: str
    id: str
    is_stage: bool = False


@dataclass
class ListBinding:
    name: str
    id: str
    is_stage: bool = False
    fields: Optional[dict[str, int]] = None


@dataclass
class TargetBinding:
    target: TargetSpec
    is_self: bool = False


@dataclass
class ParamBinding:
    name: str
    type: str


MATHOP_NAMES = {
    "abs",
    "floor",
    "ceiling",
    "sqrt",
    "sin",
    "cos",
    "tan",
    "asin",
    "acos",
    "atan",
    "ln",
    "log",
    "e ^",
    "10 ^",
}

EFFECT_NAMES = {"color", "fisheye", "whirl", "pixelate", "mosaic", "brightness", "ghost"}
SOUND_EFFECT_NAMES = {"pitch", "pan"}
PEN_PARAM_NAMES = {"color", "saturation", "brightness", "transparency"}
ROTATION_STYLE_NAMES = {"all around", "left-right", "don't rotate"}
FRONT_BACK_NAMES = {"front", "back"}
DRAG_MODE_NAMES = {"draggable", "not draggable"}
STOP_OPTION_NAMES = {"all", "this script", "other scripts"}
CURRENT_NAMES = {"YEAR", "MONTH", "DATE", "DAY", "HOUR", "MINUTE", "SECOND"}


@dataclass
class ArgSpec:
    kind: str  # value | bool | menu | field | color | target
    name: str
    menu_opcode: Optional[str] = None
    menu_field: Optional[str] = None
    allowed: Optional[set[str]] = None
    optional: bool = False
    lower: bool = False


@dataclass
class MethodSpec:
    name: str
    opcode: str
    kind: str  # command | reporter
    args: list[ArgSpec] = field(default_factory=list)


def _value_arg(name: str, optional: bool = False) -> ArgSpec:
    return ArgSpec("value", name, optional=optional)


def _bool_arg(name: str) -> ArgSpec:
    return ArgSpec("bool", name)


def _menu_arg(name: str, opcode: str, field_name: str) -> ArgSpec:
    return ArgSpec("menu", name, menu_opcode=opcode, menu_field=field_name)


def _target_arg(name: str, opcode: str, field_name: str) -> ArgSpec:
    return ArgSpec("target", name, menu_opcode=opcode, menu_field=field_name)


def _field_arg(name: str, allowed: Optional[set[str]] = None, lower: bool = False) -> ArgSpec:
    return ArgSpec("field", name, allowed=allowed, lower=lower)


def _color_arg(name: str) -> ArgSpec:
    return ArgSpec("color", name)


METHODS: dict[str, MethodSpec] = {}


def _method(
    names: Iterable[str], opcode: str, kind: str, args: Iterable[ArgSpec]
) -> MethodSpec:
    spec = MethodSpec(next(iter(names)) if not isinstance(names, str) else names, opcode, kind, list(args))
    for name in ([names] if isinstance(names, str) else names):
        METHODS[name] = spec
    return spec


_method(
    ("move",),
    "motion_movesteps",
    "command",
    [_value_arg("STEPS")],
)
_method(("turn_right",), "motion_turnright", "command", [_value_arg("DEGREES")])
_method(("turn_left",), "motion_turnleft", "command", [_value_arg("DEGREES")])
_method(
    ("goto", "goto_", "go_to"),
    "motion_goto",
    "command",
    [_target_arg("TO", "motion_goto_menu", "TO")],
)
_method(
    ("goto_xy", "go_to_xy"),
    "motion_gotoxy",
    "command",
    [_value_arg("X"), _value_arg("Y")],
)
_method(
    ("glide_to",),
    "motion_glideto",
    "command",
    [_value_arg("SECS"), _target_arg("TO", "motion_glideto_menu", "TO")],
)
_method(
    ("glide_to_xy",),
    "motion_glidesecstoxy",
    "command",
    [_value_arg("SECS"), _value_arg("X"), _value_arg("Y")],
)
_method(
    ("point_towards",),
    "motion_pointtowards",
    "command",
    [_target_arg("TOWARDS", "motion_pointtowards_menu", "TOWARDS")],
)
_method(("change_x",), "motion_changexby", "command", [_value_arg("DX")])
_method(("set_x",), "motion_setx", "command", [_value_arg("X")])
_method(("change_y",), "motion_changeyby", "command", [_value_arg("DY")])
_method(("set_y",), "motion_sety", "command", [_value_arg("Y")])
_method(("bounce_on_edge",), "motion_ifonedgebounce", "command", [])
_method(
    ("set_rotation_style",),
    "motion_setrotationstyle",
    "command",
    [_field_arg("STYLE", ROTATION_STYLE_NAMES)],
)

_method(("say",), "looks_say", "command", [_value_arg("MESSAGE")])
_method(("say_for",), "looks_sayforsecs", "command", [_value_arg("MESSAGE"), _value_arg("SECS")])
_method(("think",), "looks_think", "command", [_value_arg("MESSAGE")])
_method(("think_for",), "looks_thinkforsecs", "command", [_value_arg("MESSAGE"), _value_arg("SECS")])
_method(("show",), "looks_show", "command", [])
_method(("hide",), "looks_hide", "command", [])
_method(
    ("switch_costume", "switch_costume_to"),
    "looks_switchcostumeto",
    "command",
    [_menu_arg("COSTUME", "looks_costume", "COSTUME")],
)
_method(("next_costume",), "looks_nextcostume", "command", [])
_method(
    ("switch_backdrop", "switch_backdrop_to"),
    "looks_switchbackdropto",
    "command",
    [_menu_arg("BACKDROP", "looks_backdrops", "BACKDROP")],
)
_method(
    ("switch_backdrop_and_wait", "switch_backdrop_to_and_wait"),
    "looks_switchbackdroptoandwait",
    "command",
    [_menu_arg("BACKDROP", "looks_backdrops", "BACKDROP")],
)
_method(("next_backdrop",), "looks_nextbackdrop", "command", [])
_method(("change_size", "change_size_by"), "looks_changesizeby", "command", [_value_arg("CHANGE")])
_method(("set_size",), "looks_setsizeto", "command", [_value_arg("SIZE")])
_method(
    ("change_effect",),
    "looks_changeeffectby",
    "command",
    [_field_arg("EFFECT", EFFECT_NAMES, lower=True), _value_arg("CHANGE")],
)
_method(
    ("set_effect",),
    "looks_seteffectto",
    "command",
    [_field_arg("EFFECT", EFFECT_NAMES, lower=True), _value_arg("VALUE")],
)
_method(("clear_graphic_effects", "clear_effects"), "looks_cleargraphiceffects", "command", [])
_method(
    ("go_to_front_back",),
    "looks_gotofrontback",
    "command",
    [_field_arg("FRONT_BACK", FRONT_BACK_NAMES)],
)
_method(
    ("go_forward_backward", "go_forward_backward_layers"),
    "looks_goforwardbackwardlayers",
    "command",
    [_value_arg("NUM")],
)

_method(
    ("play_sound",),
    "sound_play",
    "command",
    [_menu_arg("SOUND_MENU", "sound_sounds_menu", "SOUND_MENU")],
)
_method(
    ("play_sound_until_done",),
    "sound_playuntildone",
    "command",
    [_menu_arg("SOUND_MENU", "sound_sounds_menu", "SOUND_MENU")],
)
_method(("stop_all_sounds",), "sound_stopallsounds", "command", [])
_method(("set_volume",), "sound_setvolumeto", "command", [_value_arg("VOLUME")])
_method(("change_volume",), "sound_changevolumeby", "command", [_value_arg("VOLUME")])
_method(
    ("set_sound_effect",),
    "sound_seteffectto",
    "command",
    [_field_arg("EFFECT", SOUND_EFFECT_NAMES, lower=True), _value_arg("VALUE")],
)
_method(("clear_sound_effects",), "sound_cleareffects", "command", [])

_method(
    ("create_clone",),
    "control_create_clone_of",
    "command",
    [_target_arg("CLONE_OPTION", "control_create_clone_of_menu", "CLONE_OPTION")],
)
_method(
    ("delete_clone", "delete_this_clone"),
    "control_delete_this_clone",
    "command",
    [],
)
_method(
    ("touching",),
    "sensing_touchingobject",
    "reporter",
    [_target_arg("TOUCHINGOBJECTMENU", "sensing_touchingobjectmenu", "TOUCHINGOBJECTMENU")],
)
_method(
    ("touching_color",),
    "sensing_touchingcolor",
    "reporter",
    [_color_arg("COLOR")],
)
_method(
    ("color_touching_color",),
    "sensing_coloristouchingcolor",
    "reporter",
    [_color_arg("COLOR"), _color_arg("COLOR2")],
)
_method(
    ("distance_to",),
    "sensing_distanceto",
    "reporter",
    [_target_arg("DISTANCETOMENU", "sensing_distancetomenu", "DISTANCETOMENU")],
)
_method(("ask_and_wait",), "sensing_askandwait", "command", [_value_arg("QUESTION")])
_method(
    ("set_drag_mode",),
    "sensing_setdragmode",
    "command",
    [_field_arg("DRAG_MODE", DRAG_MODE_NAMES, lower=True)],
)
_method(
    ("of",),
    "sensing_of",
    "reporter",
    [_field_arg("PROPERTY"), _target_arg("OBJECT", "sensing_of_object_menu", "OBJECT")],
)
_method(("pen_clear",), "pen_clear", "command", [])
_method(("stamp",), "pen_stamp", "command", [])
_method(("pen_down",), "pen_penDown", "command", [])
_method(("pen_up",), "pen_penUp", "command", [])
_method(("set_pen_color",), "pen_setPenColorToColor", "command", [_color_arg("COLOR")])
_method(
    ("change_pen_color_param",),
    "pen_changePenColorParamBy",
    "command",
    [_field_arg("COLOR_PARAM", PEN_PARAM_NAMES, lower=True), _value_arg("VALUE")],
)
_method(
    ("set_pen_color_param",),
    "pen_setPenColorParamTo",
    "command",
    [_field_arg("COLOR_PARAM", PEN_PARAM_NAMES, lower=True), _value_arg("VALUE")],
)
_method(("change_pen_size",), "pen_changePenSizeBy", "command", [_value_arg("SIZE")])
_method(("set_pen_size",), "pen_setPenSizeTo", "command", [_value_arg("SIZE")])
_method(("set_pen_shade",), "pen_setPenShadeToNumber", "command", [_value_arg("SHADE")])
_method(("change_pen_shade",), "pen_changePenShadeBy", "command", [_value_arg("SHADE")])
_method(("set_pen_hue",), "pen_setPenHueToNumber", "command", [_value_arg("HUE")])
_method(("change_pen_hue",), "pen_changePenHueBy", "command", [_value_arg("HUE")])

PROPERTY_READS = {
    "x": ("motion_xposition", None, "value"),
    "y": ("motion_yposition", None, "value"),
    "direction": ("motion_direction", None, "value"),
    "size": ("looks_size", None, "value"),
    "costume_number": ("looks_costumenumbername", "number", "number_name"),
    "costume_name": ("looks_costumenumbername", "name", "number_name"),
    "backdrop_number": ("looks_backdropnumbername", "number", "number_name"),
    "backdrop_name": ("looks_backdropnumbername", "name", "number_name"),
    "volume": ("sound_volume", None, "value"),
}

PROPERTY_WRITES = {
    "x": "motion_setx",
    "y": "motion_sety",
    "direction": "motion_pointindirection",
    "size": "looks_setsizeto",
}


@dataclass
class BlockBuilder:
    blocks: dict[str, dict[str, Any]] = field(default_factory=dict)
    counter: int = 0

    def new_id(self) -> str:
        self.counter += 1
        return f"b{self.counter}"

    def add(
        self,
        opcode: str,
        parent: Optional[str] = None,
        *,
        inputs: Optional[dict[str, Any]] = None,
        fields: Optional[dict[str, Any]] = None,
        shadow: bool = False,
        top_level: bool = False,
        x: float = 0,
        y: float = 0,
        mutation: Optional[dict[str, Any]] = None,
    ) -> str:
        block_id = self.new_id()
        block: dict[str, Any] = {
            "opcode": opcode,
            "next": None,
            "parent": parent,
            "inputs": inputs or {},
            "fields": fields or {},
            "shadow": shadow,
            "topLevel": top_level,
        }
        if top_level:
            block["x"] = x
            block["y"] = y
        if mutation is not None:
            block["mutation"] = mutation
        self.blocks[block_id] = block
        return block_id

    def add_menu(
        self,
        owner: str,
        opcode: str,
        field_name: str,
        value: str,
        broadcast_id: Optional[str] = None,
    ) -> str:
        field_value: list[Any] = [value, broadcast_id]
        return self.add(
            opcode,
            owner,
            fields={field_name: field_value},
            shadow=True,
        )

    def set_next(self, block_id: str, next_id: Optional[str]) -> None:
        self.blocks[block_id]["next"] = next_id

    def set_inputs(self, block_id: str, inputs: dict[str, Any]) -> None:
        self.blocks[block_id]["inputs"] = inputs


def scratch_string(value: Any) -> str:
    if value is None:
        return ""
    if value is True:
        return "true"
    if value is False:
        return "false"
    if isinstance(value, (int, float)):
        return lua_tostring_number(value)
    if isinstance(value, str):
        return value
    raise CompileError(f"cannot use {type(value).__name__} as a Scratch value")


def _color_hex(value: Any) -> Optional[str]:
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        if isinstance(value, float):
            if not value.is_integer():
                return None
            number = int(value)
        else:
            number = value
        if number < 0 or number > 0xFFFFFF:
            return None
        return f"#{number:06x}"
    if isinstance(value, str):
        text = value.strip()
        if re.fullmatch(r"#[0-9a-fA-F]{6}", text):
            return text.lower()
        if re.fullmatch(r"#[0-9a-fA-F]{3}", text):
            return "#" + "".join(ch * 2 for ch in text[1:].lower())
        try:
            number = int(text, 0)
        except ValueError:
            return None
        if 0 <= number <= 0xFFFFFF:
            return f"#{number:06x}"
    return None


class BroadcastTable:
    """Case-insensitive broadcast registry shared by all targets."""

    def __init__(self, declared: Iterable[str]) -> None:
        self.names: list[str] = []
        self.ids: dict[str, str] = {}
        self.canonical: dict[str, str] = {}
        for name in declared:
            self.add(name)

    def add(self, name: str) -> tuple[str, str]:
        lower = name.lower()
        if lower in self.ids:
            return self.canonical[lower], self.ids[lower]
        canonical = name
        broadcast_id = f"broadcast_{len(self.names) + 1}"
        self.names.append(canonical)
        self.ids[lower] = broadcast_id
        self.canonical[lower] = canonical
        return canonical, broadcast_id

    def get(self, name: str) -> tuple[str, str]:
        return self.add(name)

    def default(self) -> tuple[str, str]:
        if not self.names:
            return self.add("message1")
        first = self.names[0]
        return first, self.ids[first.lower()]


class Context:
    def __init__(
        self,
        project: ProjectSpec,
        target: TargetSpec,
        builder: BlockBuilder,
        env: dict[str, Any],
        *,
        path: Optional[str],
        optimize: int,
        warnings: list[str],
        broadcasts: Optional[BroadcastTable] = None,
    ) -> None:
        self.project = project
        self.target = target
        self.builder = builder
        self.env = env
        self.path = path
        self.optimize = optimize
        self.warnings = warnings
        self.broadcasts = broadcasts if broadcasts is not None else BroadcastTable(project.broadcasts)
        self.scopes: list[dict[str, Any]] = []
        self.hidden_counter = 0
        self.current_proc: Optional[ProcedureSpec] = None
        self.loop_depth = 0
        self.compiler: Any = None

    def push_scope(self) -> None:
        self.scopes.append({})

    def pop_scope(self) -> None:
        self.scopes.pop()

    def bind(self, name: str, value: Any) -> None:
        self.scopes[-1][name] = value

    def lookup(self, name: str) -> Any:
        for scope in reversed(self.scopes):
            if name in scope:
                return scope[name]
        return None

    def fail(self, node: Node, message: str) -> None:
        raise CompileError(message, path=self.path, line=node.line, col=node.col)

    def hidden_name(self, base: str, existing: Iterable[str]) -> str:
        existing_set = set(existing)
        self.hidden_counter += 1
        candidate = f"{base}${self.hidden_counter}"
        while candidate in existing_set:
            self.hidden_counter += 1
            candidate = f"{base}${self.hidden_counter}"
        return candidate

    def ensure_hidden_var(self, base: str) -> VarBinding:
        name = self.hidden_name(base, self.target.variables.keys())
        spec = VariableSpec(name, "", self.project.ids.variable())
        self.target.variables[name] = spec
        return VarBinding(spec.name, spec.id, self.target.is_stage)

    def ensure_hidden_list(self, base: str, items: Optional[list[Any]] = None) -> ListBinding:
        name = self.hidden_name(base, self.target.lists.keys())
        spec = ListSpec(name, list(items or []), self.project.ids.list())
        self.target.lists[name] = spec
        return ListBinding(spec.name, spec.id, self.target.is_stage)

    def ensure_named_var(self, name: str) -> VarBinding:
        existing = self.target.variables.get(name)
        if existing is not None:
            return VarBinding(existing.name, existing.id, self.target.is_stage)
        spec = VariableSpec(name, "", self.project.ids.variable())
        self.target.variables[name] = spec
        return VarBinding(spec.name, spec.id, self.target.is_stage)

    def ensure_named_list(self, name: str) -> ListBinding:
        existing = self.target.lists.get(name)
        if existing is not None:
            return ListBinding(existing.name, existing.id, self.target.is_stage)
        spec = ListSpec(name, [], self.project.ids.list())
        self.target.lists[name] = spec
        return ListBinding(spec.name, spec.id, self.target.is_stage)

    def broadcast_for(self, name: str) -> tuple[str, str]:
        return self.broadcasts.get(name)

    def default_broadcast(self) -> tuple[str, str]:
        return self.broadcasts.default()


# -- input encoding ---------------------------------------------------------


def _prim_input(value: str, type_code: int) -> list[Any]:
    return [1, [type_code, value]]


def _ref_input(ref: Ref, default_type: int = 4, boolean: bool = False) -> list[Any]:
    if ref.kind == "listobj":
        ref = Ref("list", name=ref.name, id=ref.id)
    if ref.kind == "prim":
        type_code = ref.type if ref.type in (4, 10) else default_type
        return _prim_input(scratch_string(ref.value), type_code)
    if boolean:
        if ref.kind == "block":
            return [2, ref.block_id]
        if ref.kind == "var":
            return [2, [12, ref.name, ref.id]]
        if ref.kind == "list":
            return [2, [13, ref.name, ref.id]]
        if ref.kind == "target":
            return [1, [10, ref.value or ""]]
        return [1, [10, ""]]
    if ref.kind == "block":
        return [3, ref.block_id, [default_type, ""]]
    if ref.kind == "var":
        return [3, [12, ref.name, ref.id], [default_type, ""]]
    if ref.kind == "list":
        return [3, [13, ref.name, ref.id], [default_type, ""]]
    if ref.kind == "target":
        return [1, [10, ref.value or ""]]
    return [1, [default_type, ""]]


def _menu_ref_input(ref: Ref, default_type: int = 10) -> Any:
    if ref.kind == "listobj":
        ref = Ref("list", name=ref.name, id=ref.id)
    if ref.kind == "block":
        return ref.block_id
    if ref.kind == "var":
        return [12, ref.name, ref.id]
    if ref.kind == "list":
        return [13, ref.name, ref.id]
    if ref.kind == "prim":
        type_code = ref.type if ref.type in (4, 10) else default_type
        return [type_code, scratch_string(ref.value)]
    if ref.kind == "target":
        return [10, ref.value or ""]
    return [default_type, ""]


def _menu_value(value: Any) -> str:
    if value is None:
        return ""
    if value is True:
        return "true"
    if value is False:
        return "false"
    if isinstance(value, (int, float)):
        return lua_tostring_number(value)
    return str(value)


# -- literal / target / data helpers ---------------------------------------


def _const(expr: Expr, ctx: Context) -> Any:
    try:
        return const_value(expr, ctx.env, ctx.path)
    except CompileError:
        raise


def _const_string(expr: Expr, ctx: Context, what: str) -> str:
    value = _const(expr, ctx)
    if not isinstance(value, str):
        ctx.fail(expr, f"{what} must be a string literal")
    return value


def _const_number(expr: Expr, ctx: Context, what: str) -> float:
    value = _const(expr, ctx)
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        ctx.fail(expr, f"{what} must be a numeric literal")
    return float(value)


def _const_bool(expr: Expr, ctx: Context, what: str) -> bool:
    value = _const(expr, ctx)
    if not isinstance(value, bool):
        ctx.fail(expr, f"{what} must be true or false")
    return value


def _target_ref(expr: Expr, ctx: Context) -> Optional[Ref]:
    if isinstance(expr, Name):
        binding = ctx.lookup(expr.name)
        if isinstance(binding, TargetBinding):
            return Ref(
                "target",
                target_name=binding.target.name,
                target_spec=binding.target,
                is_self=binding.is_self,
                value=binding.target.name,
            )
        return None
    if (
        isinstance(expr, FieldAccess)
        and isinstance(expr.obj, Name)
        and expr.obj.name == "scratch"
        and expr.name == "stage"
    ):
        return Ref(
            "target",
            target_name=ctx.project.stage.name,
            target_spec=ctx.project.stage,
            is_self=False,
            value=ctx.project.stage.name,
        )
    return None


def _require_target(expr: Expr, ctx: Context) -> Ref:
    ref = _target_ref(expr, ctx)
    if ref is None:
        ctx.fail(expr, "expected a target object (self or scratch.stage)")
    return ref


def _vars_target(expr: Expr, ctx: Context) -> Optional[Ref]:
    if isinstance(expr, FieldAccess) and expr.name == "vars":
        return _target_ref(expr.obj, ctx)
    return None


def _lists_target(expr: Expr, ctx: Context) -> Optional[Ref]:
    if isinstance(expr, FieldAccess) and expr.name == "lists":
        return _target_ref(expr.obj, ctx)
    return None


def _list_ref(expr: Expr, ctx: Context) -> Optional[ListBinding]:
    if isinstance(expr, Name):
        binding = ctx.lookup(expr.name)
        if isinstance(binding, ListBinding):
            return binding
        return None
    target_ref = _lists_target(expr, ctx)
    if target_ref is not None and isinstance(expr, FieldAccess):
        # self.lists.name
        if isinstance(expr.obj, FieldAccess):
            name_node = expr.obj
            if isinstance(name_node, FieldAccess):
                pass
        # handled below by the container form
    if isinstance(expr, FieldAccess):
        container = expr.obj
        target = _lists_target(container, ctx) if isinstance(container, FieldAccess) else None
        if target is not None:
            name = expr.name
            target_spec = target.target_spec
            assert target_spec is not None
            spec = target_spec.lists.get(name)
            if spec is None:
                ctx.fail(expr, f"unknown list '{name}' on target '{target_spec.name}'")
            return ListBinding(spec.name, spec.id, target_spec.is_stage)
    if isinstance(expr, Index):
        container = expr.obj
        target = _lists_target(container, ctx) if isinstance(container, FieldAccess) else None
        if target is not None:
            name = _const_string(expr.key, ctx, "list name")
            target_spec = target.target_spec
            assert target_spec is not None
            spec = target_spec.lists.get(name)
            if spec is None:
                ctx.fail(expr, f"unknown list '{name}' on target '{target_spec.name}'")
            return ListBinding(spec.name, spec.id, target_spec.is_stage)
    return None


def _var_ref_from_expr(expr: Expr, ctx: Context) -> Optional[VarBinding]:
    if not isinstance(expr, FieldAccess) and not isinstance(expr, Index):
        return None
    container = expr.obj
    target: Optional[Ref] = None
    if isinstance(container, FieldAccess) and isinstance(container.obj, Expr):
        target = _vars_target(container, ctx)
    if target is None:
        return None
    if isinstance(expr, FieldAccess):
        name = expr.name
    else:
        name = _const_string(expr.key, ctx, "variable name")
    target_spec = target.target_spec
    assert target_spec is not None
    spec = target_spec.variables.get(name)
    if spec is None:
        ctx.fail(expr, f"unknown variable '{name}' on target '{target_spec.name}'")
    return VarBinding(spec.name, spec.id, target_spec.is_stage)


def _target_menu_value(ref: Ref, *, for_of: bool = False) -> str:
    target = ref.target_spec
    if target is None:
        return ref.value or ""
    if ref.is_self and not for_of:
        return "_myself_" if not target.is_stage else "_stage_"
    if target.is_stage:
        return "_stage_" if for_of else target.name
    if for_of:
        return target.name
    return "_myself_" if ref.is_self else target.name


def _menu_input(
    expr: Expr,
    ctx: Context,
    owner: str,
    opcode: str,
    field_name: str,
    *,
    default: str = "",
    for_of: bool = False,
) -> list[Any]:
    target_ref = _target_ref(expr, ctx)
    if target_ref is not None:
        value = _target_menu_value(target_ref, for_of=for_of)
        menu_id = ctx.builder.add_menu(owner, opcode, field_name, value)
        return [1, menu_id]
    if isinstance(expr, (StringLit, NumberLit, TrueLit, FalseLit, NilLit)):
        value = _menu_value(_const(expr, ctx))
        menu_id = ctx.builder.add_menu(owner, opcode, field_name, value)
        return [1, menu_id]
    # A variable that is a compile-time constant could be used directly, but
    # treating it as a reporter is always valid and preserves runtime values.
    ref = _compile_expr(expr, owner, ctx)
    if ref.kind == "prim":
        value = _menu_value(ref.value)
        menu_id = ctx.builder.add_menu(owner, opcode, field_name, value)
        return [1, menu_id]
    menu_id = ctx.builder.add_menu(owner, opcode, field_name, default)
    return [3, _menu_ref_input(ref, 10), menu_id]


def _broadcast_menu_input(expr: Expr, ctx: Context, owner: str) -> list[Any]:
    value: Optional[str] = None
    if isinstance(expr, StringLit):
        value = expr.value
    else:
        try:
            const = _const(expr, ctx)
        except CompileError:
            const = None
        if isinstance(const, str):
            value = const
    if value is not None:
        name, broadcast_id = ctx.broadcast_for(value)
        menu_id = ctx.builder.add_menu(owner, "event_broadcast_menu", "BROADCAST_OPTION", name, broadcast_id)
        return [1, menu_id]
    name, broadcast_id = ctx.default_broadcast()
    menu_id = ctx.builder.add_menu(owner, "event_broadcast_menu", "BROADCAST_OPTION", name, broadcast_id)
    ref = _compile_expr(expr, owner, ctx)
    return [3, _menu_ref_input(ref, 10), menu_id]


def _field_value(
    expr: Expr,
    ctx: Context,
    allowed: Optional[set[str]],
    *,
    lower: bool = False,
    what: str = "field",
) -> str:
    value = _const(expr, ctx)
    if not isinstance(value, str):
        ctx.fail(expr, f"{what} must be a string literal")
    if lower:
        value = value.lower()
    if allowed is not None and value not in allowed:
        ctx.fail(
            expr,
            f"unsupported {what} '{value}' (expected one of: "
            + ", ".join(sorted(allowed))
            + ")",
        )
    return value


def _color_input(expr: Expr, ctx: Context, owner: str) -> list[Any]:
    try:
        const = _const(expr, ctx)
    except CompileError:
        const = _MISSING
    if const is not _MISSING:
        hex_value = _color_hex(const)
        if hex_value is None:
            ctx.fail(expr, "expected a color such as 0xFF0000 or '#ff0000'")
        return [1, [9, hex_value]]
    ref = _compile_expr(expr, owner, ctx)
    return [3, _menu_ref_input(ref, 10), [9, "#000000"]]


class _Missing:
    pass


_MISSING = _Missing()


def _bool_input(expr: Expr, ctx: Context, owner: str) -> list[Any]:
    if isinstance(expr, Call) and isinstance(expr.func, FieldAccess):
        fn = expr.func
        if (
            isinstance(fn.obj, Name)
            and fn.obj.name == "scratch"
            and fn.name == "bool"
            and len(expr.args) == 1
        ):
            return _coerce_boolean(expr.args[0], ctx, owner)
    return _coerce_boolean(expr, ctx, owner)


def _coerce_boolean(expr: Expr, ctx: Context, owner: str) -> list[Any]:
    if isinstance(expr, (TrueLit, FalseLit, NilLit)):
        return [1, [10, scratch_string(_const(expr, ctx))]]
    if isinstance(expr, (StringLit, NumberLit)):
        return [1, [10, scratch_string(_const(expr, ctx))]]
    ref = _compile_expr(expr, owner, ctx)
    return _ref_input(ref, boolean=True)


def _value_input(expr: Expr, ctx: Context, owner: str, default_type: int = 4) -> list[Any]:
    ref = _compile_expr(expr, owner, ctx)
    if ref.kind == "listobj":
        ref = Ref("list", name=ref.name, id=ref.id)
    return _ref_input(ref, default_type)


class Compiler:
    def __init__(
        self,
        project: ProjectSpec,
        env: dict[str, Any],
        *,
        path: Optional[str],
        optimize: int = 3,
        assets_dir: Optional[str] = None,
    ) -> None:
        self.project = project
        self.env = env
        self.path = path
        self.optimize = max(0, min(3, optimize))
        self.assets_dir = assets_dir
        self.warnings: list[str] = []
        self.broadcasts = BroadcastTable(project.broadcasts)
        self.compiled: dict[int, TargetSpec] = {}

    # -- public entry --------------------------------------------------
    def compile_project(self) -> dict[str, Any]:
        targets = [self.project.stage] + self.project.sprites
        for target in targets:
            self.compile_target(target)
        return self.emit_project()

    # -- sequence/chaining --------------------------------------------
    def _is_yield_call(self, expr: Expr) -> bool:
        return (
            isinstance(expr, Call)
            and isinstance(expr.func, FieldAccess)
            and isinstance(expr.func.obj, Name)
            and expr.func.obj.name == "scratch"
            and expr.func.name == "yield"
            and not expr.args
        )

    def _strip_yield(self, stats: list[Stmt]) -> list[Stmt]:
        result = list(stats)
        while result and isinstance(result[-1], Empty):
            result.pop()
        if result and isinstance(result[-1], CallStmt) and self._is_yield_call(
            result[-1].call
        ):
            result.pop()
            while result and isinstance(result[-1], Empty):
                result.pop()
        return result

    def compile_sequence(
        self,
        block: Block,
        parent: Optional[str],
        ctx: Context,
        *,
        new_scope: bool = True,
        strip_yield: bool = False,
        terminal_return: bool = False,
    ) -> Optional[str]:
        if new_scope:
            ctx.push_scope()
        stats = self._strip_yield(block.stats) if strip_yield else block.stats
        first: Optional[str] = None
        prev: Optional[str] = None
        for stmt in stats:
            result = self.compile_stmt(stmt, prev if prev is not None else parent, ctx)
            if result is None:
                continue
            if isinstance(result, tuple):
                first_id, last_id = result
            else:
                first_id = last_id = result
            if prev is not None:
                ctx.builder.blocks[prev]["next"] = first_id
            else:
                first = first_id
            prev = last_id
        if block.ret is not None:
            if block.ret.exprs:
                ctx.fail(block.ret, "returning a value is not supported")
            if not terminal_return:
                if ctx.current_proc is not None:
                    ctx.fail(
                        block.ret,
                        "bare return is not supported inside a procedure "
                        "(Scratch cannot return early from a custom block)",
                    )
                stop_id = self._add(
                    ctx,
                    "control_stop",
                    prev if prev is not None else parent,
                    fields={"STOP_OPTION": ["this script", None]},
                )
                ctx.builder.blocks[stop_id]["mutation"] = {
                    "tagName": "mutation",
                    "children": [],
                    "hasnext": "false",
                }
                if prev is not None:
                    ctx.builder.blocks[prev]["next"] = stop_id
                else:
                    first = stop_id
                prev = stop_id
        if new_scope:
            ctx.pop_scope()
        return first

    # -- statements ----------------------------------------------------
    def compile_stmt(
        self, stmt: Stmt, parent: Optional[str], ctx: Context
    ) -> Optional[Any]:
        if isinstance(stmt, Empty):
            return None
        if isinstance(stmt, Local):
            return self.compile_local(stmt, parent, ctx)
        if isinstance(stmt, Assign):
            return self.compile_assign(stmt, parent, ctx)
        if isinstance(stmt, CallStmt):
            return self.compile_call_statement(stmt.call, parent, ctx)
        if isinstance(stmt, If):
            return self.compile_if(stmt, parent, ctx)
        if isinstance(stmt, While):
            return self.compile_while(stmt, parent, ctx)
        if isinstance(stmt, Repeat):
            return self.compile_repeat(stmt, parent, ctx)
        if isinstance(stmt, NumFor):
            return self.compile_numeric_for(stmt, parent, ctx)
        if isinstance(stmt, GenericFor):
            return self.compile_generic_for(stmt, parent, ctx)
        if isinstance(stmt, Do):
            return self.compile_sequence(stmt.body, parent, ctx)
        if isinstance(stmt, Break):
            ctx.fail(
                stmt,
                "break is not supported: Scratch has no loop break block "
                "(restructure the loop with a condition)",
            )
        if isinstance(stmt, Return):
            if stmt.exprs:
                ctx.fail(stmt, "returning a value is not supported")
            return None
        if isinstance(stmt, (FunctionStmt, LocalFunction)):
            ctx.fail(
                stmt,
                "nested function declarations are not supported inside "
                "script or procedure bodies",
            )
        if isinstance(stmt, (Goto, Label)):
            ctx.fail(stmt, "goto and labels are not supported by Scratch")
        ctx.fail(stmt, f"unsupported statement {type(stmt).__name__}")

    def _add(
        self,
        ctx: Context,
        opcode: str,
        parent: Optional[str],
        *,
        inputs: Optional[dict[str, Any]] = None,
        fields: Optional[dict[str, Any]] = None,
    ) -> str:
        return ctx.builder.add(opcode, parent, inputs=inputs, fields=fields)

    # -- if ------------------------------------------------------------
    def _choose_if_branch(self, stmt: If, ctx: Context) -> tuple[Optional[Block], bool]:
        if self.optimize < 2:
            return None, False
        for cond, body in stmt.clauses:
            try:
                value = _const(cond, ctx)
            except CompileError:
                return None, False
            if isinstance(value, bool):
                if value:
                    return body, True
                continue
            if value is not None:
                return body, True
        return (stmt.else_body if stmt.else_body else Block(stmt.line, stmt.col, [], None)), True

    def compile_if(self, stmt: If, parent: Optional[str], ctx: Context) -> Optional[str]:
        chosen, folded = self._choose_if_branch(stmt, ctx)
        if folded:
            if chosen is None or (not chosen.stats and chosen.ret is None):
                return None
            return self.compile_sequence(chosen, parent, ctx)
        return self._compile_if_clause(stmt, 0, parent, ctx)

    def _compile_if_clause(
        self, stmt: If, index: int, parent: Optional[str], ctx: Context
    ) -> str:
        cond, body = stmt.clauses[index]
        last = index == len(stmt.clauses) - 1
        has_else = (not last) or stmt.else_body is not None
        opcode = "control_if_else" if has_else else "control_if"
        block_id = self._add(ctx, opcode, parent)
        inputs: dict[str, Any] = {"CONDITION": _bool_input(cond, ctx, block_id)}
        sub = self.compile_sequence(body, block_id, ctx)
        if sub is not None:
            inputs["SUBSTACK"] = [2, sub]
        if has_else:
            nested: Optional[str]
            if not last:
                nested = self._compile_if_clause(stmt, index + 1, block_id, ctx)
            elif stmt.else_body is not None:
                nested = self.compile_sequence(stmt.else_body, block_id, ctx)
            else:
                nested = None
            if nested is not None:
                inputs["SUBSTACK2"] = [2, nested]
        ctx.builder.set_inputs(block_id, inputs)
        return block_id

    # -- loops ---------------------------------------------------------
    def _loop_yields(self, stats: list[Stmt]) -> bool:
        if not stats:
            return False
        last = stats[-1]
        if isinstance(last, CallStmt) and self._is_yield_call(last.call):
            return True
        yielding = {
            "wait",
            "broadcast_and_wait",
            "ask_and_wait",
            "wait_until",
            "play_sound_until_done",
        }
        for stmt in stats:
            if isinstance(stmt, CallStmt) and isinstance(stmt.call, Call):
                call = stmt.call
                if (
                    isinstance(call.func, FieldAccess)
                    and isinstance(call.func.obj, Name)
                    and call.func.obj.name == "scratch"
                    and call.func.name in yielding
                ):
                    return True
            if isinstance(stmt, CallStmt) and isinstance(stmt.call, MethodCall):
                if stmt.call.name in (
                    "wait",
                    "glide_to",
                    "glide_to_xy",
                    "say_for",
                    "think_for",
                    "switch_backdrop_and_wait",
                    "broadcast_and_wait",
                    "ask_and_wait",
                    "play_sound_until_done",
                ):
                    return True
        return False

    def _warn_loop_yield(self, body: Block, ctx: Context, node: Node) -> None:
        if not self._loop_yields(body.stats):
            self.warnings.append(
                f"{ctx.path}:{node.line}:{node.col}: warning: loop body has no "
                "trailing scratch.yield(); Scratch still yields once per "
                "iteration, but direct Lua execution will not"
            )

    def compile_while(self, stmt: While, parent: Optional[str], ctx: Context) -> str:
        self._warn_loop_yield(stmt.body, ctx, stmt)
        stats = self._strip_yield(stmt.body.stats)
        if isinstance(stmt.cond, TrueLit):
            block_id = self._add(ctx, "control_forever", parent)
            sub = self.compile_sequence(
                Block(stmt.body.line, stmt.body.col, stats, None), block_id, ctx
            )
            if sub is not None:
                ctx.builder.set_inputs(block_id, {"SUBSTACK": [2, sub]})
            return block_id
        if (
            isinstance(stmt.cond, UnOp)
            and stmt.cond.op == "not"
            and not stats
        ):
            block_id = self._add(ctx, "control_wait_until", parent)
            ctx.builder.set_inputs(
                block_id, {"CONDITION": _bool_input(stmt.cond.operand, ctx, block_id)}
            )
            return block_id
        block_id = self._add(ctx, "control_while", parent)
        inputs = {"CONDITION": _bool_input(stmt.cond, ctx, block_id)}
        sub = self.compile_sequence(
            Block(stmt.body.line, stmt.body.col, stats, None), block_id, ctx
        )
        if sub is not None:
            inputs["SUBSTACK"] = [2, sub]
        ctx.builder.set_inputs(block_id, inputs)
        return block_id

    def _last_block(self, ctx: Context, first: Optional[str]) -> Optional[str]:
        if first is None:
            return None
        last = first
        current = ctx.builder.blocks[first]["next"]
        seen: set[str] = {first}
        while current is not None and current not in seen:
            seen.add(current)
            last = current
            current = ctx.builder.blocks[current]["next"]
        return last

    def compile_repeat(self, stmt: Repeat, parent: Optional[str], ctx: Context) -> Any:
        # Native Lua repeat/until is a do-while.  Scratch has only while-not
        # loops, so duplicate the body once before lowering the tail.
        self._warn_loop_yield(stmt.body, ctx, stmt)
        stats = self._strip_yield(stmt.body.stats)
        first = self.compile_sequence(
            Block(stmt.body.line, stmt.body.col, stats, None), parent, ctx
        )
        block_id = self._add(ctx, "control_while", parent)
        negated = UnOp(stmt.cond.line, stmt.cond.col, "not", stmt.cond)
        inputs: dict[str, Any] = {"CONDITION": _bool_input(negated, ctx, block_id)}
        sub = self.compile_sequence(
            Block(stmt.body.line, stmt.body.col, stats, None), block_id, ctx
        )
        if sub is not None:
            inputs["SUBSTACK"] = [2, sub]
        ctx.builder.set_inputs(block_id, inputs)
        if first is None:
            return block_id
        last = self._last_block(ctx, first)
        if last is not None:
            ctx.builder.blocks[last]["next"] = block_id
        return (first, block_id)

    # -- numeric for ---------------------------------------------------
    def _contains_name(self, node: Any, name: str) -> bool:
        if isinstance(node, Name):
            return node.name == name
        if isinstance(node, Node):
            for field_name in node.__dataclass_fields__:
                if field_name in ("line", "col"):
                    continue
                value = getattr(node, field_name)
                if self._contains_name(value, name):
                    return True
            return False
        if isinstance(node, (list, tuple)):
            return any(self._contains_name(item, name) for item in node)
        return False

    def _count_expr(
        self, stmt: NumFor, start: Expr, stop: Expr, step: float
    ) -> Expr:
        if step == 1 and isinstance(start, NumberLit) and start.value == 1:
            return stop
        one = NumberLit(stmt.line, stmt.col, 1)
        step_node = NumberLit(stmt.line, stmt.col, step)
        difference = BinOp(stmt.line, stmt.col, "-", stop, start)
        quotient = BinOp(stmt.line, stmt.col, "//", difference, step_node)
        return BinOp(stmt.line, stmt.col, "+", quotient, one)

    def compile_numeric_for(
        self, stmt: NumFor, parent: Optional[str], ctx: Context
    ) -> Optional[str]:
        step = 1.0
        if stmt.step is not None:
            step = _const_number(stmt.step, ctx, "numeric for step")
            if step == 0:
                ctx.fail(stmt.step, "numeric for step must not be zero")
        self._warn_loop_yield(stmt.body, ctx, stmt)
        used = self._contains_name(stmt.body, stmt.name.name)
        if stmt.name.name != "_" and used:
            return self._compile_numeric_for_used(stmt, parent, ctx, step)
        # Discarded loop variable: compile directly to control_repeat.
        count_expr = self._count_expr(stmt, stmt.start, stmt.stop, step)
        if self.optimize >= 2:
            try:
                start_value = _const(stmt.start, ctx)
                stop_value = _const(stmt.stop, ctx)
                if isinstance(start_value, (int, float)) and not isinstance(
                    start_value, bool
                ) and isinstance(stop_value, (int, float)) and not isinstance(
                    stop_value, bool
                ):
                    count = int(
                        __import__("math").floor(
                            (float(stop_value) - float(start_value)) / step
                        )
                        + 1
                    )
                    if count <= 0:
                        return None
                    count_expr = NumberLit(stmt.line, stmt.col, count)
            except CompileError:
                pass
        block_id = self._add(ctx, "control_repeat", parent)
        inputs = {"TIMES": _value_input(count_expr, ctx, block_id, 4)}
        sub = self.compile_sequence(stmt.body, block_id, ctx, strip_yield=True)
        if sub is not None:
            inputs["SUBSTACK"] = [2, sub]
        ctx.builder.set_inputs(block_id, inputs)
        return block_id

    def _compile_numeric_for_used(
        self, stmt: NumFor, parent: Optional[str], ctx: Context, step: float
    ) -> str:
        binding = ctx.ensure_hidden_var(stmt.name.name)
        set_id = self._add(
            ctx,
            "data_setvariableto",
            parent,
            fields={"VARIABLE": [binding.name, binding.id]},
        )
        ctx.builder.set_inputs(
            set_id, {"VALUE": _value_input(stmt.start, ctx, set_id, 4)}
        )
        repeat_id = self._add(ctx, "control_repeat", set_id)
        ctx.builder.blocks[set_id]["next"] = repeat_id
        count_expr = self._count_expr(stmt, stmt.start, stmt.stop, step)
        inputs: dict[str, Any] = {
            "TIMES": _value_input(count_expr, ctx, repeat_id, 4)
        }
        stats = self._strip_yield(stmt.body.stats)
        step_expr: Expr = NumberLit(stmt.line, stmt.col, step)
        increment = Assign(
            stmt.line,
            stmt.col,
            [Name(stmt.line, stmt.col, stmt.name.name)],
            [
                BinOp(
                    stmt.line,
                    stmt.col,
                    "+",
                    Name(stmt.line, stmt.col, stmt.name.name),
                    step_expr,
                )
            ],
        )
        body = Block(stmt.body.line, stmt.body.col, stats + [increment], None)
        ctx.push_scope()
        ctx.bind(stmt.name.name, binding)
        sub = self.compile_sequence(body, repeat_id, ctx)
        ctx.pop_scope()
        if sub is not None:
            inputs["SUBSTACK"] = [2, sub]
        ctx.builder.set_inputs(repeat_id, inputs)
        return (set_id, repeat_id)

    # -- generic for ---------------------------------------------------
    def compile_generic_for(
        self, stmt: GenericFor, parent: Optional[str], ctx: Context
    ) -> str:
        if len(stmt.exprs) != 1:
            ctx.fail(stmt, "generic for supports exactly one iterator expression")
        expr = stmt.exprs[0]
        if not (
            isinstance(expr, Call)
            and isinstance(expr.func, Name)
            and expr.func.name in ("ipairs", "pairs")
            and len(expr.args) == 1
        ):
            ctx.fail(
                stmt,
                "generic for supports ipairs(list) only; pairs and other "
                "iterators are not representable in Scratch",
            )
        self._warn_loop_yield(stmt.body, ctx, stmt)
        if expr.func.name == "pairs":
            ctx.fail(
                stmt,
                "pairs() is not supported; only ipairs over an array list is "
                "representable in Scratch",
            )
        list_ref = self._listobj(expr.args[0], ctx)
        if list_ref is None:
            ctx.fail(expr.args[0], "ipairs expects a Scratch list")
        if len(stmt.names) not in (1, 2):
            ctx.fail(stmt, "ipairs loop must bind one or two variables")
        index_binding = ctx.ensure_hidden_var(stmt.names[0].name)
        value_binding = (
            ctx.ensure_hidden_var(stmt.names[1].name)
            if len(stmt.names) == 2
            else None
        )
        block_id = self._add(ctx, "control_for_each", parent)
        fields = {"VARIABLE": [index_binding.name, index_binding.id]}
        length_block = self._add(ctx, "data_lengthoflist", block_id)
        ctx.builder.blocks[length_block]["fields"] = {
            "LIST": [list_ref.name, list_ref.id]
        }
        inputs: dict[str, Any] = {"VALUE": [3, length_block, [4, ""]]}
        stats: list[Stmt] = []
        if value_binding is not None:
            stats.append(
                Assign(
                    stmt.line,
                    stmt.col,
                    [Name(stmt.names[1].line, stmt.names[1].col, stmt.names[1].name)],
                    [
                        _ListItemExpr(
                            stmt.names[1].line,
                            stmt.names[1].col,
                            list_ref.list_binding,
                            Name(
                                stmt.names[0].line,
                                stmt.names[0].col,
                                stmt.names[0].name,
                            ),
                        )
                    ],
                )
            )
        stats.extend(self._strip_yield(stmt.body.stats))
        body = Block(stmt.body.line, stmt.body.col, stats, None)
        ctx.push_scope()
        ctx.bind(stmt.names[0].name, index_binding)
        if value_binding is not None:
            ctx.bind(stmt.names[1].name, value_binding)
        sub = self.compile_sequence(body, block_id, ctx)
        ctx.pop_scope()
        if sub is not None:
            inputs["SUBSTACK"] = [2, sub]
        ctx.builder.set_inputs(block_id, inputs)
        ctx.builder.blocks[block_id]["fields"] = fields
        return block_id

    # -- locals --------------------------------------------------------
    def compile_local(
        self, stmt: Local, parent: Optional[str], ctx: Context
    ) -> Optional[tuple[str, str]]:
        if len(stmt.exprs) > len(stmt.names):
            ctx.fail(stmt, "too many values in local declaration")
        bindings: list[tuple[Name, Any, Optional[Expr]]] = []
        for index, name in enumerate(stmt.names):
            initial = stmt.exprs[index] if index < len(stmt.exprs) else None
            if isinstance(initial, FunctionExpr):
                ctx.fail(
                    initial,
                    f"local function value for '{name.name}' is not supported "
                    "inside a script or procedure",
                )
            if isinstance(initial, Table):
                binding = self._local_table_binding(name.name, ctx)
                bindings.append((name, binding, initial))
            elif initial is not None:
                existing = self._listobj(initial, ctx)
                if existing is not None:
                    bindings.append((name, existing.list_binding, None))
                else:
                    bindings.append((name, ctx.ensure_hidden_var(name.name), initial))
            else:
                bindings.append((name, ctx.ensure_hidden_var(name.name), None))

        first: Optional[str] = None
        last: Optional[str] = None

        def append(block_id: str) -> None:
            nonlocal first, last
            if last is not None:
                ctx.builder.blocks[last]["next"] = block_id
            else:
                first = block_id
            last = block_id

        for name, binding, initial in bindings:
            if isinstance(binding, VarBinding):
                block_id = self._add(
                    ctx,
                    "data_setvariableto",
                    last if last is not None else parent,
                    fields={"VARIABLE": [binding.name, binding.id]},
                )
                value_expr: Expr = initial if initial is not None else NilLit(name.line, name.col)
                ctx.builder.set_inputs(
                    block_id, {"VALUE": _value_input(value_expr, ctx, block_id, 10)}
                )
                append(block_id)
            elif isinstance(binding, ListBinding):
                self._emit_list_reset(
                    binding, initial, last if last is not None else parent, ctx, append
                )
        for name, binding, _initial in bindings:
            ctx.bind(name.name, binding)
            if isinstance(binding, ListBinding) and ctx.current_proc is not None:
                self.warnings.append(
                    f"{ctx.path}:{name.line}:{name.col}: warning: local table "
                    f"'{name.name}' in a procedure is not re-entrant"
                )
        return (first, last) if first is not None and last is not None else None

    def _local_table_binding(self, name: str, ctx: Context) -> ListBinding:
        binding = ctx.ensure_hidden_list(name)
        return binding

    def _emit_list_reset(
        self,
        binding: ListBinding,
        initial: Optional[Expr],
        parent: Optional[str],
        ctx: Context,
        append: Any,
    ) -> None:
        if initial is None:
            # A bare `local t` is nil in Lua, and `local u = t` aliases an
            # existing list; neither may clear the underlying Scratch list.
            return
        delete_id = self._add(
            ctx, "data_deletealloflist", parent, fields={"LIST": [binding.name, binding.id]}
        )
        append(delete_id)
        if not isinstance(initial, Table):
            return
        if initial.fields and all(f.kind == "pos" for f in initial.fields):
            for field in initial.fields:
                add_id = self._add(
                    ctx,
                    "data_addtolist",
                    delete_id,
                    fields={"LIST": [binding.name, binding.id]},
                )
                ctx.builder.set_inputs(
                    add_id, {"ITEM": _value_input(field.value, ctx, add_id, 10)}
                )
                append(add_id)
            return
        fields: dict[str, int] = {}
        values: list[Expr] = []
        for field in initial.fields:
            if field.kind == "pos":
                ctx.fail(field, "mixed array/keyed table initializers are not supported")
            if field.kind == "named":
                key = field.key.value  # type: ignore[union-attr]
            else:
                key_value = _const(field.key, ctx)  # type: ignore[arg-type]
                if not isinstance(key_value, str):
                    ctx.fail(field, "table field keys must be string literals")
                key = key_value
            if isinstance(field.value, Table):
                ctx.fail(
                    field.value,
                    "nested table initializers are not supported",
                )
            if key in fields:
                ctx.fail(field, f"duplicate table field '{key}'")
            fields[key] = len(values) + 1
            values.append(field.value)
        binding.fields = fields
        for value in values:
            add_id = self._add(
                ctx,
                "data_addtolist",
                delete_id,
                fields={"LIST": [binding.name, binding.id]},
            )
            ctx.builder.set_inputs(
                add_id, {"ITEM": _value_input(value, ctx, add_id, 10)}
            )
            append(add_id)

    # -- assignments ---------------------------------------------------
    def _var_target(self, expr: Expr, ctx: Context) -> Optional[VarBinding]:
        binding = _var_ref_from_expr(expr, ctx)
        if binding is not None:
            return binding
        if isinstance(expr, Name):
            found = ctx.lookup(expr.name)
            if isinstance(found, VarBinding):
                return found
        return None

    def _list_target(
        self, expr: Expr, ctx: Context
    ) -> Optional[tuple[ListBinding, Expr]]:
        if isinstance(expr, Index):
            obj = expr.obj
            binding: Optional[ListBinding] = None
            if isinstance(obj, Name):
                found = ctx.lookup(obj.name)
                if isinstance(found, ListBinding):
                    binding = found
            if binding is None:
                ref = _list_ref(obj, ctx)
                binding = ref
            if binding is None:
                return None
            if binding.fields is not None:
                try:
                    key = _const(expr.key, ctx)
                except CompileError:
                    key = _MISSING
                if isinstance(key, str) and key in binding.fields:
                    index_expr: Expr = NumberLit(expr.key.line, expr.key.col, binding.fields[key])
                    return binding, index_expr
            return binding, expr.key
        if isinstance(expr, FieldAccess):
            if isinstance(expr.obj, Name):
                found = ctx.lookup(expr.obj.name)
                if (
                    isinstance(found, ListBinding)
                    and found.fields is not None
                    and expr.name in found.fields
                ):
                    return found, NumberLit(expr.line, expr.col, found.fields[expr.name])
            return None
        return None

    def _same_var(self, left: Expr, right: Expr, ctx: Context) -> bool:
        a = self._var_target(left, ctx)
        b = self._var_target(right, ctx)
        return a is not None and b is not None and a.id == b.id

    def _append_index(self, index_expr: Expr, binding: ListBinding, ctx: Context) -> bool:
        if not isinstance(index_expr, BinOp) or index_expr.op != "+":
            return False
        left, right = index_expr.left, index_expr.right
        if not (isinstance(right, NumberLit) and right.value == 1):
            left, right = right, left
        if not (isinstance(right, NumberLit) and right.value == 1):
            return False
        return self._is_list_length_expr(left, binding, ctx)

    def _is_list_length_expr(
        self, expr: Expr, binding: ListBinding, ctx: Context
    ) -> bool:
        if isinstance(expr, UnOp) and expr.op == "#":
            ref = self._listobj(expr.operand, ctx)
            return ref is not None and ref.id == binding.id
        if (
            isinstance(expr, Call)
            and isinstance(expr.func, FieldAccess)
            and isinstance(expr.func.obj, Name)
            and expr.func.obj.name == "scratch"
            and expr.func.name in ("list_length", "length_of_list")
            and expr.args
        ):
            try:
                name = _const_string(expr.args[0], ctx, "list name")
            except CompileError:
                return False
            return name == binding.name
        return False

    def compile_assign(
        self, stmt: Assign, parent: Optional[str], ctx: Context
    ) -> Any:
        if len(stmt.targets) != 1:
            ctx.fail(
                stmt,
                "multiple assignment is not supported (assign one variable at a time)",
            )
        value_expr: Expr = stmt.exprs[0] if stmt.exprs else NilLit(stmt.line, stmt.col)
        target = stmt.targets[0]
        binding = self._var_target(target, ctx)
        if binding is not None:
            change: Optional[Expr] = None
            if isinstance(value_expr, BinOp) and value_expr.op in ("+", "-"):
                if self._same_var(target, value_expr.left, ctx):
                    change = value_expr.right
                    if value_expr.op == "-":
                        change = UnOp(
                            value_expr.right.line,
                            value_expr.right.col,
                            "-",
                            value_expr.right,
                        )
            if change is not None:
                block_id = self._add(
                    ctx,
                    "data_changevariableby",
                    parent,
                    fields={"VARIABLE": [binding.name, binding.id]},
                )
                ctx.builder.set_inputs(
                    block_id, {"VALUE": _value_input(change, ctx, block_id, 4)}
                )
                return block_id
            block_id = self._add(
                ctx,
                "data_setvariableto",
                parent,
                fields={"VARIABLE": [binding.name, binding.id]},
            )
            ctx.builder.set_inputs(
                block_id, {"VALUE": _value_input(value_expr, ctx, block_id, 10)}
            )
            return block_id

        whole_list = _list_ref(target, ctx)
        if whole_list is not None:
            if not isinstance(value_expr, Table):
                ctx.fail(value_expr, "a Scratch list can only be assigned a table literal")
            if value_expr.fields:
                ctx.fail(
                    value_expr,
                    "assigning a non-empty table literal to a Scratch list is not "
                    "supported; clear it and use table.insert or scratch.list_add",
                )
            return self._add(
                ctx,
                "data_deletealloflist",
                parent,
                fields={"LIST": [whole_list.name, whole_list.id]},
            )

        if isinstance(target, FieldAccess):
            target_ref = _target_ref(target.obj, ctx)
            if target_ref is not None:
                prop = target.name
                if prop in PROPERTY_WRITES:
                    block_id = self._add(ctx, PROPERTY_WRITES[prop], parent)
                    input_name = {
                        "x": "X",
                        "y": "Y",
                        "size": "SIZE",
                        "direction": "DIRECTION",
                    }[prop]
                    ctx.builder.set_inputs(
                        block_id, {input_name: _value_input(value_expr, ctx, block_id, 4)}
                    )
                    return block_id
                if prop == "visible":
                    try:
                        visible = _const_bool(value_expr, ctx, "self.visible")
                    except CompileError:
                        ctx.fail(
                            value_expr,
                            "self.visible can only be assigned true or false",
                        )
                    return self._add(ctx, "looks_show" if visible else "looks_hide", parent)
                if prop in PROPERTY_READS:
                    ctx.fail(target, f"'self.{prop}' is read-only")
                if prop in ("vars", "lists"):
                    ctx.fail(target, f"cannot assign to self.{prop}")
            # keyed local table field
            list_target = self._list_target(target, ctx)
            if list_target is None:
                ctx.fail(target, f"unsupported assignment target '{_describe_expr(target)}'")

        list_target = self._list_target(target, ctx)
        if list_target is not None:
            list_binding, index_expr = list_target
            if self._append_index(index_expr, list_binding, ctx):
                block_id = self._add(
                    ctx,
                    "data_addtolist",
                    parent,
                    fields={"LIST": [list_binding.name, list_binding.id]},
                )
                ctx.builder.set_inputs(
                    block_id, {"ITEM": _value_input(value_expr, ctx, block_id, 10)}
                )
                return block_id
            block_id = self._add(
                ctx,
                "data_replaceitemoflist",
                parent,
                fields={"LIST": [list_binding.name, list_binding.id]},
            )
            inputs = {
                "INDEX": _value_input(index_expr, ctx, block_id, 4),
                "ITEM": _value_input(value_expr, ctx, block_id, 10),
            }
            ctx.builder.set_inputs(block_id, inputs)
            return block_id

        if isinstance(target, Name):
            found = ctx.lookup(target.name)
            if isinstance(found, ParamBinding):
                ctx.fail(
                    target,
                    f"cannot assign to procedure parameter '{target.name}'",
                )
            if isinstance(found, ListBinding):
                if not isinstance(value_expr, Table):
                    ctx.fail(
                        value_expr,
                        f"local table '{target.name}' can only be reassigned "
                        "to a table literal",
                    )
                first: Optional[str] = None
                last: Optional[str] = None

                def append(block_id: str) -> None:
                    nonlocal first, last
                    if last is not None:
                        ctx.builder.blocks[last]["next"] = block_id
                    else:
                        first = block_id
                    last = block_id

                self._emit_list_reset(found, value_expr, parent, ctx, append)
                return (first, last) if first and last else None
        ctx.fail(target, "unsupported assignment target")

    # -- expression helpers -------------------------------------------
    def _listobj(self, expr: Expr, ctx: Context) -> Optional[Ref]:
        binding = _list_ref(expr, ctx)
        if binding is None:
            return None
        return Ref(
            "listobj",
            name=binding.name,
            id=binding.id,
            list_binding=binding,
        )

    def _list_item_ref(
        self,
        binding: ListBinding,
        index_expr: Expr,
        parent: Optional[str],
        ctx: Context,
    ) -> Ref:
        if binding.fields is not None:
            try:
                key = _const(index_expr, ctx)
            except CompileError:
                key = _MISSING
            if isinstance(key, str) and key in binding.fields:
                index_expr = NumberLit(index_expr.line, index_expr.col, binding.fields[key])
        block_id = self._add(
            ctx,
            "data_itemoflist",
            parent,
            fields={"LIST": [binding.name, binding.id]},
        )
        ctx.builder.set_inputs(
            block_id, {"INDEX": _value_input(index_expr, ctx, block_id, 4)}
        )
        return Ref("block", block_id=block_id)

    def _list_length_ref(
        self, binding: ListBinding, parent: Optional[str], ctx: Context
    ) -> Ref:
        block_id = self._add(
            ctx,
            "data_lengthoflist",
            parent,
            fields={"LIST": [binding.name, binding.id]},
        )
        return Ref("block", block_id=block_id)

    def _property_ref(
        self,
        target: Ref,
        prop: str,
        parent: Optional[str],
        ctx: Context,
        node: Optional[Node] = None,
    ) -> Ref:
        node = node or Node(0, 0)
        spec = PROPERTY_READS.get(prop)
        if spec is None:
            if prop == "visible":
                ctx.fail(
                    node,
                    "self.visible has no Scratch reporter; track visibility in "
                    "a variable if the script needs to read it",
                )
            ctx.fail(node, f"unsupported target property '{prop}'")
        opcode, field_value, _kind = spec
        block_id = self._add(ctx, opcode, parent)
        if field_value is not None:
            ctx.builder.blocks[block_id]["fields"] = {
                "NUMBER_NAME": [field_value, None]
            }
        return Ref("block", block_id=block_id)

    def _compile_expr(self, expr: Expr, parent: Optional[str], ctx: Context) -> Ref:
        if self.optimize >= 3 and not isinstance(
            expr, (Name, FieldAccess, Index, Call, MethodCall, _ListItemExpr)
        ):
            try:
                folded = _const(expr, ctx)
            except CompileError:
                folded = _MISSING
            if folded is not _MISSING and (
                isinstance(folded, (bool, int, float, str)) or folded is None
            ):
                if isinstance(folded, bool) or isinstance(folded, str) or folded is None:
                    return Ref("prim", value=folded, type=10)
                return Ref("prim", value=folded, type=4)
        if isinstance(expr, NilLit):
            return Ref("prim", value="", type=10)
        if isinstance(expr, TrueLit):
            return Ref("prim", value=True, type=10)
        if isinstance(expr, FalseLit):
            return Ref("prim", value=False, type=10)
        if isinstance(expr, NumberLit):
            return Ref("prim", value=expr.value, type=4)
        if isinstance(expr, StringLit):
            return Ref("prim", value=expr.value, type=10)
        if isinstance(expr, Paren):
            return self._compile_expr(expr.expr, parent, ctx)
        if isinstance(expr, Name):
            binding = ctx.lookup(expr.name)
            if isinstance(binding, VarBinding):
                return Ref("var", name=binding.name, id=binding.id)
            if isinstance(binding, ParamBinding):
                opcode = (
                    "argument_reporter_boolean"
                    if binding.type == "boolean"
                    else "argument_reporter_string_number"
                )
                block_id = self._add(
                    ctx,
                    opcode,
                    parent,
                    fields={"VALUE": [binding.name, None]},
                )
                return Ref("block", block_id=block_id)
            if isinstance(binding, ListBinding):
                return Ref(
                    "listobj",
                    name=binding.name,
                    id=binding.id,
                    list_binding=binding,
                )
            if isinstance(binding, TargetBinding):
                return Ref(
                    "target",
                    target_name=binding.target.name,
                    target_spec=binding.target,
                    is_self=binding.is_self,
                    value=binding.target.name,
                )
            if isinstance(binding, (int, float, str, bool)) or binding is None:
                if expr.name in ctx.env:
                    value = ctx.env[expr.name]
                    if isinstance(value, (bool, int, float, str)) or value is None:
                        return Ref("prim", value=value, type=10 if isinstance(value, str) or value is None else 4)
            if expr.name in ctx.env:
                value = ctx.env[expr.name]
                if isinstance(value, (bool, int, float, str)) or value is None:
                    return Ref("prim", value=value, type=10 if isinstance(value, str) or value is None else 4)
                ctx.fail(expr, f"constant '{expr.name}' is not a Scratch value")
            if expr.name in ctx.target.variables:
                spec = ctx.target.variables[expr.name]
                return Ref("var", name=spec.name, id=spec.id)
            if expr.name in ctx.project.stage.variables:
                spec = ctx.project.stage.variables[expr.name]
                return Ref("var", name=spec.name, id=spec.id)
            ctx.fail(expr, f"unknown identifier '{expr.name}'")
        if isinstance(expr, FieldAccess):
            var = _var_ref_from_expr(expr, ctx)
            if var is not None:
                return Ref("var", name=var.name, id=var.id)
            listobj = self._listobj(expr, ctx)
            if listobj is not None:
                return listobj
            target = _target_ref(expr.obj, ctx)
            if target is not None:
                return self._property_ref(target, expr.name, parent, ctx, expr)
            if (
                isinstance(expr.obj, Name)
                and expr.obj.name == "scratch"
                and expr.name == "stage"
            ):
                return Ref(
                    "target",
                    target_name=ctx.project.stage.name,
                    target_spec=ctx.project.stage,
                    value=ctx.project.stage.name,
                )
            if isinstance(expr.obj, Name) and expr.obj.name == "math":
                constants = {"pi": 3.141592653589793, "huge": float("inf")}
                if expr.name in constants:
                    return Ref("prim", value=constants[expr.name], type=4)
                ctx.fail(expr, f"unsupported math constant 'math.{expr.name}'")
            if isinstance(expr.obj, Name):
                local = ctx.lookup(expr.obj.name)
                if isinstance(local, ListBinding) and local.fields and expr.name in local.fields:
                    index = NumberLit(expr.line, expr.col, local.fields[expr.name])
                    return self._list_item_ref(local, index, parent, ctx)
            ctx.fail(expr, f"unsupported field access '{_describe_expr(expr)}'")
        if isinstance(expr, Index):
            var = _var_ref_from_expr(expr, ctx)
            if var is not None:
                return Ref("var", name=var.name, id=var.id)
            listobj = self._listobj(expr.obj, ctx)
            if listobj is not None:
                return self._list_item_ref(
                    listobj.list_binding, expr.key, parent, ctx
                )
            if isinstance(expr.obj, Name):
                local = ctx.lookup(expr.obj.name)
                if isinstance(local, ListBinding):
                    return self._list_item_ref(local, expr.key, parent, ctx)
            if isinstance(expr.obj, Name) and expr.obj.name == "math":
                ctx.fail(expr, "indexing math constants is not supported")
            ctx.fail(expr, f"unsupported index expression '{_describe_expr(expr)}'")
        if isinstance(expr, UnOp):
            if expr.op == "#":
                listobj = self._listobj(expr.operand, ctx)
                if listobj is not None:
                    return self._list_length_ref(
                        listobj.list_binding, parent, ctx
                    )
                block_id = self._add(ctx, "operator_length", parent)
                ctx.builder.set_inputs(
                    block_id, {"STRING": _value_input(expr.operand, ctx, block_id, 10)}
                )
                return Ref("block", block_id=block_id)
            if expr.op == "-":
                block_id = self._add(ctx, "operator_subtract", parent)
                ctx.builder.set_inputs(
                    block_id,
                    {
                        "NUM1": _prim_input("0", 4),
                        "NUM2": _value_input(expr.operand, ctx, block_id, 4),
                    },
                )
                return Ref("block", block_id=block_id)
            if expr.op == "not":
                block_id = self._add(ctx, "operator_not", parent)
                ctx.builder.set_inputs(
                    block_id, {"OPERAND": _bool_input(expr.operand, ctx, block_id)}
                )
                return Ref("block", block_id=block_id)
            ctx.fail(
                expr,
                f"unary operator '{expr.op}' is not supported by Scratch",
            )
        if isinstance(expr, BinOp):
            return self._compile_binop(expr, parent, ctx)
        if isinstance(expr, Call):
            return self._compile_call_expr(expr, parent, ctx)
        if isinstance(expr, MethodCall):
            return self._compile_method_expr(expr, parent, ctx)
        if isinstance(expr, _ListItemExpr):
            return self._list_item_ref(expr.binding, expr.index, parent, ctx)
        if isinstance(expr, Table):
            ctx.fail(
                expr,
                "table values are only supported as local list/table "
                "initializers",
            )
        if isinstance(expr, FunctionExpr):
            ctx.fail(expr, "function values are not valid Scratch expressions")
        if isinstance(expr, Vararg):
            ctx.fail(expr, "'...' is not supported in Scratch scripts")
        ctx.fail(expr, f"unsupported expression '{_describe_expr(expr)}'")

    def _compile_binop(self, expr: BinOp, parent: Optional[str], ctx: Context) -> Ref:
        op = expr.op
        if op in ("+", "-", "*", "/", "%"):
            opcode = {
                "+": "operator_add",
                "-": "operator_subtract",
                "*": "operator_multiply",
                "/": "operator_divide",
                "%": "operator_mod",
            }[op]
            block_id = self._add(ctx, opcode, parent)
            ctx.builder.set_inputs(
                block_id,
                {
                    "NUM1": _value_input(expr.left, ctx, block_id, 4),
                    "NUM2": _value_input(expr.right, ctx, block_id, 4),
                },
            )
            return Ref("block", block_id=block_id)
        if op == "//":
            block_id = self._add(
                ctx, "operator_mathop", parent
            )
            ctx.builder.blocks[block_id]["fields"] = {"OPERATOR": ["floor", None]}
            division = BinOp(expr.line, expr.col, "/", expr.left, expr.right)
            ctx.builder.set_inputs(
                block_id, {"NUM": _value_input(division, ctx, block_id, 4)}
            )
            return Ref("block", block_id=block_id)
        if op == "^":
            ctx.fail(
                expr,
                "operator '^' has no general Scratch equivalent; use "
                "scratch.mathop('e ^', x)",
            )
        if op == "..":
            block_id = self._add(ctx, "operator_join", parent)
            ctx.builder.set_inputs(
                block_id,
                {
                    "STRING1": _value_input(expr.left, ctx, block_id, 10),
                    "STRING2": _value_input(expr.right, ctx, block_id, 10),
                },
            )
            return Ref("block", block_id=block_id)
        if op in ("and", "or"):
            block_id = self._add(
                ctx, "operator_and" if op == "and" else "operator_or", parent
            )
            ctx.builder.set_inputs(
                block_id,
                {
                    "OPERAND1": _bool_input(expr.left, ctx, block_id),
                    "OPERAND2": _bool_input(expr.right, ctx, block_id),
                },
            )
            return Ref("block", block_id=block_id)
        if op in ("<", ">", "==", "~=", "<=", ">="):
            if op == "~=":
                return self._negated_comparison(expr, "operator_equals", parent, ctx)
            if op == "<=":
                return self._negated_comparison(expr, "operator_gt", parent, ctx)
            if op == ">=":
                return self._negated_comparison(expr, "operator_lt", parent, ctx)
            opcode = {
                "<": "operator_lt",
                ">": "operator_gt",
                "==": "operator_equals",
            }[op]
            block_id = self._add(ctx, opcode, parent)
            ctx.builder.set_inputs(
                block_id,
                {
                    "OPERAND1": _value_input(expr.left, ctx, block_id, 10),
                    "OPERAND2": _value_input(expr.right, ctx, block_id, 10),
                },
            )
            return Ref("block", block_id=block_id)
        ctx.fail(
            expr,
            f"bitwise operator '{op}' is not supported by Scratch",
        )

    def _negated_comparison(
        self, expr: BinOp, opcode: str, parent: Optional[str], ctx: Context
    ) -> Ref:
        outer = self._add(ctx, "operator_not", parent)
        inner = self._add(ctx, opcode, outer)
        ctx.builder.set_inputs(
            inner,
            {
                "OPERAND1": _value_input(expr.left, ctx, inner, 10),
                "OPERAND2": _value_input(expr.right, ctx, inner, 10),
            },
        )
        ctx.builder.set_inputs(outer, {"OPERAND": [2, inner]})
        return Ref("block", block_id=outer)

    # -- method calls --------------------------------------------------
    def _current_target_ref(self, ctx: Context) -> Ref:
        return Ref(
            "target",
            target_name=ctx.target.name,
            target_spec=ctx.target,
            is_self=True,
            value=ctx.target.name,
        )

    def _build_method(
        self,
        spec: MethodSpec,
        target: Ref,
        args: list[Expr],
        parent: Optional[str],
        ctx: Context,
        node: Node,
    ) -> Ref:
        if len(args) != len(spec.args):
            ctx.fail(
                node,
                f"'{spec.name}' takes {len(spec.args)} argument(s), got {len(args)}",
            )
        block_id = self._add(ctx, spec.opcode, parent)
        inputs: dict[str, Any] = {}
        fields: dict[str, Any] = {}
        for arg_spec, arg_expr in zip(spec.args, args):
            if arg_spec.kind == "value":
                inputs[arg_spec.name] = _value_input(arg_expr, ctx, block_id, 4)
            elif arg_spec.kind == "bool":
                inputs[arg_spec.name] = _bool_input(arg_expr, ctx, block_id)
            elif arg_spec.kind == "color":
                inputs[arg_spec.name] = _color_input(arg_expr, ctx, block_id)
            elif arg_spec.kind in ("menu", "target"):
                assert arg_spec.menu_opcode is not None and arg_spec.menu_field is not None
                inputs[arg_spec.name] = _menu_input(
                    arg_expr,
                    ctx,
                    block_id,
                    arg_spec.menu_opcode,
                    arg_spec.menu_field,
                    for_of=(spec.name == "of"),
                )
            elif arg_spec.kind == "field":
                value = _field_value(
                    arg_expr,
                    ctx,
                    arg_spec.allowed,
                    lower=arg_spec.lower,
                    what=f"{spec.name} field {arg_spec.name}",
                )
                fields[arg_spec.name] = [value, None]
            else:
                ctx.fail(node, f"internal: unknown argument kind {arg_spec.kind}")
        ctx.builder.set_inputs(block_id, inputs)
        ctx.builder.blocks[block_id]["fields"] = fields
        return Ref("block", block_id=block_id)

    def _compile_method_expr(
        self, expr: MethodCall, parent: Optional[str], ctx: Context
    ) -> Ref:
        target = _require_target(expr.obj, ctx)
        if expr.name in ctx.target.procedures:
            ctx.fail(
                expr,
                f"custom block '{expr.name}' does not return a value",
            )
        spec = METHODS.get(expr.name)
        if spec is None:
            ctx.fail(
                expr,
                f"unknown method '{expr.name}' (known methods: "
                + ", ".join(sorted(METHODS))
                + ")",
            )
        if spec.kind != "reporter":
            ctx.fail(
                expr,
                f"method '{expr.name}' is a command and cannot be used as an "
                "expression",
            )
        return self._build_method(spec, target, expr.args, parent, ctx, expr)

    # -- free expressions ---------------------------------------------
    def _operator_block(
        self,
        ctx: Context,
        parent: Optional[str],
        opcode: str,
        inputs: dict[str, Any],
        fields: Optional[dict[str, Any]] = None,
    ) -> Ref:
        block_id = self._add(ctx, opcode, parent)
        ctx.builder.set_inputs(block_id, inputs)
        if fields:
            ctx.builder.blocks[block_id]["fields"] = fields
        for input_value in inputs.values():
            if not isinstance(input_value, list):
                continue
            for item in input_value[1:]:
                if isinstance(item, str) and item in ctx.builder.blocks:
                    ctx.builder.blocks[item]["parent"] = block_id
        return Ref("block", block_id=block_id)

    def _compile_call_expr(
        self, expr: Call, parent: Optional[str], ctx: Context
    ) -> Ref:
        func = expr.func
        if isinstance(func, FieldAccess) and isinstance(func.obj, Name):
            if func.obj.name == "scratch":
                return self._compile_scratch_expr(
                    func.name, expr.args, expr, parent, ctx
                )
            if func.obj.name == "math":
                return self._compile_math_expr(func.name, expr.args, expr, parent, ctx)
            if func.obj.name == "table":
                ctx.fail(
                    expr,
                    f"table.{func.name} cannot be used as an expression in "
                    "this position",
                )
        if isinstance(func, Name):
            if func.name == "print":
                ctx.fail(expr, "print is not supported in a Scratch project")
            if func.name in ("tonumber", "tostring"):
                if len(expr.args) != 1:
                    ctx.fail(expr, f"{func.name} takes one argument")
                if func.name == "tonumber":
                    return self._operator_block(
                        ctx,
                        parent,
                        "operator_add",
                        {
                            "NUM1": _value_input(expr.args[0], ctx, None, 10),
                            "NUM2": _prim_input("0", 4),
                        },
                    )
                return self._operator_block(
                    ctx,
                    parent,
                    "operator_join",
                    {
                        "STRING1": _value_input(expr.args[0], ctx, None, 10),
                        "STRING2": _prim_input("", 10),
                    },
                )
            if func.name in ("ipairs", "pairs"):
                ctx.fail(
                    expr,
                    f"{func.name} is only supported directly in a generic for",
                )
            ctx.fail(expr, f"unknown function '{func.name}' (only scratch.* functions are supported)")
        ctx.fail(expr, "unsupported function call")

    def _compile_math_expr(
        self, name: str, args: list[Expr], node: Node, parent: Optional[str], ctx: Context
    ) -> Ref:
        if name in ("floor", "ceil", "abs", "sqrt", "sin", "cos", "tan", "asin", "acos", "atan"):
            if len(args) != 1:
                ctx.fail(node, f"math.{name} takes one argument")
            op = "ceiling" if name == "ceil" else name
            return self._mathop_ref(op, args[0], parent, ctx)
        if name == "log":
            if len(args) == 1:
                return self._mathop_ref("ln", args[0], parent, ctx)
            if len(args) == 2:
                base = _const(args[1], ctx)
                if base == 10:
                    return self._mathop_ref("log", args[0], parent, ctx)
            ctx.fail(node, "math.log supports only one argument or base 10")
        if name == "exp":
            if len(args) != 1:
                ctx.fail(node, "math.exp takes one argument")
            return self._mathop_ref("e ^", args[0], parent, ctx)
        if name == "random":
            if len(args) == 0:
                low = NumberLit(node.line, node.col, 0)
                high = NumberLit(node.line, node.col, 1)
            elif len(args) == 1:
                low = NumberLit(node.line, node.col, 1)
                high = args[0]
            elif len(args) == 2:
                low, high = args
            else:
                ctx.fail(node, "math.random takes zero, one, or two arguments")
            return self._operator_block(
                ctx,
                parent,
                "operator_random",
                {
                    "FROM": _value_input(low, ctx, None, 4),
                    "TO": _value_input(high, ctx, None, 4),
                },
            )
        ctx.fail(node, f"math.{name} has no Scratch equivalent; use scratch.mathop")

    def _mathop_ref(
        self, operator: str, expr: Expr, parent: Optional[str], ctx: Context
    ) -> Ref:
        block_id = self._add(ctx, "operator_mathop", parent)
        ctx.builder.blocks[block_id]["fields"] = {"OPERATOR": [operator, None]}
        ctx.builder.set_inputs(
            block_id, {"NUM": _value_input(expr, ctx, block_id, 4)}
        )
        return Ref("block", block_id=block_id)

    def _legacy_var(
        self, name: str, global_scope: bool, node: Node, ctx: Context
    ) -> VarBinding:
        if global_scope:
            spec = ctx.project.stage.variables.get(name)
            if spec is None:
                ctx.fail(node, f"unknown global variable '{name}'")
            return VarBinding(spec.name, spec.id, True)
        spec = ctx.target.variables.get(name)
        if spec is not None:
            return VarBinding(spec.name, spec.id, ctx.target.is_stage)
        spec = ctx.project.stage.variables.get(name)
        if spec is not None:
            return VarBinding(spec.name, spec.id, True)
        ctx.fail(node, f"unknown variable '{name}'")

    def _legacy_list(
        self, name: str, global_scope: bool, node: Node, ctx: Context
    ) -> ListBinding:
        if global_scope:
            spec = ctx.project.stage.lists.get(name)
            if spec is None:
                ctx.fail(node, f"unknown global list '{name}'")
            return ListBinding(spec.name, spec.id, True)
        spec = ctx.target.lists.get(name)
        if spec is not None:
            return ListBinding(spec.name, spec.id, ctx.target.is_stage)
        spec = ctx.project.stage.lists.get(name)
        if spec is not None:
            return ListBinding(spec.name, spec.id, True)
        ctx.fail(node, f"unknown list '{name}'")

    def _with_global(
        self, args: list[Expr], base: int, node: Node, ctx: Context
    ) -> tuple[list[Expr], bool]:
        if len(args) == base + 1:
            flag = _const_string(args[-1], ctx, "scope argument")
            if flag != "global":
                ctx.fail(args[-1], "the final data argument must be \"global\"")
            return args[:-1], True
        if len(args) != base:
            ctx.fail(node, f"expected {base} or {base + 1} arguments, got {len(args)}")
        return args, False

    def _list_and_rest(
        self, args: list[Expr], base: int, node: Node, ctx: Context
    ) -> tuple[ListBinding, list[Expr]]:
        if len(args) == base:
            native = self._listobj(args[0], ctx)
            if native is not None:
                return native.list_binding, args[1:]
        stripped, global_scope = self._with_global(args, base, node, ctx)
        list_name = _const_string(stripped[0], ctx, "list name")
        return self._legacy_list(list_name, global_scope, node, ctx), stripped[1:]

    def _compile_scratch_expr(
        self, name: str, args: list[Expr], node: Node, parent: Optional[str], ctx: Context
    ) -> Ref:
        target = self._current_target_ref(ctx)
        if name == "x":
            self._arity(name, args, 0, node, ctx)
            return self._property_ref(target, "x", parent, ctx)
        if name == "y":
            self._arity(name, args, 0, node, ctx)
            return self._property_ref(target, "y", parent, ctx)
        if name == "direction":
            self._arity(name, args, 0, node, ctx)
            return self._property_ref(target, "direction", parent, ctx)
        if name == "size":
            self._arity(name, args, 0, node, ctx)
            return self._property_ref(target, "size", parent, ctx)
        if name in ("costume_number", "costume_name", "backdrop_number", "backdrop_name"):
            self._arity(name, args, 0, node, ctx)
            prop = name
            return self._property_ref(target, prop, parent, ctx)
        if name == "volume":
            self._arity(name, args, 0, node, ctx)
            return self._operator_block(ctx, parent, "sound_volume", {})
        if name == "get":
            stripped, global_scope = self._with_global(args, 1, node, ctx)
            var_name = _const_string(stripped[0], ctx, "variable name")
            binding = self._legacy_var(var_name, global_scope, node, ctx)
            return Ref("var", name=binding.name, id=binding.id)
        if name in ("list_item", "list_index_of", "list_length", "list_contains", "list_contents"):
            if name == "list_length":
                binding, _rest = self._list_and_rest(args, 1, node, ctx)
                return self._list_length_ref(binding, parent, ctx)
            if name == "list_contents":
                binding, _rest = self._list_and_rest(args, 1, node, ctx)
                return self._operator_block(
                    ctx, parent, "data_listcontents", {},
                    {"LIST": [binding.name, binding.id]},
                )
            binding, rest = self._list_and_rest(args, 2, node, ctx)
            second = rest[0]
            if name == "list_item":
                block_id = self._add(
                    ctx, "data_itemoflist", parent,
                    fields={"LIST": [binding.name, binding.id]},
                )
                ctx.builder.set_inputs(
                    block_id, {"INDEX": _value_input(second, ctx, block_id, 4)}
                )
                return Ref("block", block_id=block_id)
            if name == "list_index_of":
                block_id = self._add(
                    ctx, "data_itemnumoflist", parent,
                    fields={"LIST": [binding.name, binding.id]},
                )
                ctx.builder.set_inputs(
                    block_id, {"ITEM": _value_input(second, ctx, block_id, 10)}
                )
                return Ref("block", block_id=block_id)
            block_id = self._add(
                ctx, "data_listcontainsitem", parent,
                fields={"LIST": [binding.name, binding.id]},
            )
            ctx.builder.set_inputs(
                block_id, {"ITEM": _value_input(second, ctx, block_id, 10)}
            )
            return Ref("block", block_id=block_id)
        if name == "of":
            stripped, _global = self._with_global(args, 2, node, ctx)
            prop = _field_value(stripped[0], ctx, None, what="sensing_of property")
            block_id = self._add(ctx, "sensing_of", parent)
            ctx.builder.blocks[block_id]["fields"] = {"PROPERTY": [prop, None]}
            ctx.builder.set_inputs(
                block_id,
                {
                    "OBJECT": _menu_input(
                        stripped[1],
                        ctx,
                        block_id,
                        "sensing_of_object_menu",
                        "OBJECT",
                        for_of=True,
                    )
                },
            )
            return Ref("block", block_id=block_id)
        if name in ("answer", "mouse_down", "mouse_x", "mouse_y", "timer", "loudness", "username", "days_since_2000"):
            self._arity(name, args, 0, node, ctx)
            opcode = {
                "answer": "sensing_answer",
                "mouse_down": "sensing_mousedown",
                "mouse_x": "sensing_mousex",
                "mouse_y": "sensing_mousey",
                "timer": "sensing_timer",
                "loudness": "sensing_loudness",
                "username": "sensing_username",
                "days_since_2000": "sensing_dayssince2000",
            }[name]
            return self._operator_block(ctx, parent, opcode, {})
        if name == "current":
            self._arity(name, args, 1, node, ctx)
            unit = _field_value(args[0], ctx, CURRENT_NAMES, what="current unit")
            return self._operator_block(
                ctx, parent, "sensing_current", {}, {"CURRENTMENU": [unit, None]}
            )
        if name == "key_pressed":
            self._arity(name, args, 1, node, ctx)
            block_id = self._add(ctx, "sensing_keypressed", parent)
            ctx.builder.set_inputs(
                block_id,
                {
                    "KEY_OPTION": _menu_input(
                        args[0], ctx, block_id, "sensing_keyoptions", "KEY_OPTION"
                    )
                },
            )
            return Ref("block", block_id=block_id)
        if name == "bool":
            self._arity(name, args, 1, node, ctx)
            return self._compile_expr(args[0], parent, ctx)
        if name == "sprite":
            self._arity(name, args, 1, node, ctx)
            value = _const(args[0], ctx)
            if not isinstance(value, str):
                ctx.fail(args[0], "sprite() expects a sprite name string")
            return Ref("prim", value=value, type=10)
        if name in ("touching", "touching_color", "color_touching_color", "distance_to"):
            spec = METHODS[name]
            return self._build_method(spec, target, args, parent, ctx, node)
        if name == "random":
            self._arity(name, args, 2, node, ctx)
            return self._operator_block(
                ctx, parent, "operator_random",
                {
                    "FROM": _value_input(args[0], ctx, None, 4),
                    "TO": _value_input(args[1], ctx, None, 4),
                },
            )
        if name == "round":
            self._arity(name, args, 1, node, ctx)
            return self._operator_block(
                ctx, parent, "operator_round",
                {"NUM": _value_input(args[0], ctx, None, 4)},
            )
        if name == "mathop":
            self._arity(name, args, 2, node, ctx)
            operator = _field_value(args[0], ctx, MATHOP_NAMES, what="mathop operator")
            return self._mathop_ref(operator, args[1], parent, ctx)
        if name in ("abs", "floor", "ceil", "ceiling", "sqrt", "sin", "cos", "tan", "asin", "acos", "atan", "ln", "log"):
            self._arity(name, args, 1, node, ctx)
            operator = "ceiling" if name == "ceil" else name
            return self._mathop_ref(operator, args[0], parent, ctx)
        if name in ("exp", "pow10"):
            self._arity(name, args, 1, node, ctx)
            return self._mathop_ref("e ^" if name == "exp" else "10 ^", args[0], parent, ctx)
        if name in ("letter_of", "length", "contains", "join", "mod"):
            if name == "letter_of":
                self._arity(name, args, 2, node, ctx)
                return self._operator_block(
                    ctx, parent, "operator_letter_of",
                    {
                        "LETTER": _value_input(args[0], ctx, None, 4),
                        "STRING": _value_input(args[1], ctx, None, 10),
                    },
                )
            if name == "length":
                self._arity(name, args, 1, node, ctx)
                return self._operator_block(
                    ctx, parent, "operator_length",
                    {"STRING": _value_input(args[0], ctx, None, 10)},
                )
            if name == "contains":
                self._arity(name, args, 2, node, ctx)
                return self._operator_block(
                    ctx, parent, "operator_contains",
                    {
                        "STRING1": _value_input(args[0], ctx, None, 10),
                        "STRING2": _value_input(args[1], ctx, None, 10),
                    },
                )
            if name == "join":
                self._arity(name, args, 2, node, ctx)
                return self._operator_block(
                    ctx, parent, "operator_join",
                    {
                        "STRING1": _value_input(args[0], ctx, None, 10),
                        "STRING2": _value_input(args[1], ctx, None, 10),
                    },
                )
            self._arity(name, args, 2, node, ctx)
            return self._operator_block(
                ctx, parent, "operator_mod",
                {
                    "NUM1": _value_input(args[0], ctx, None, 4),
                    "NUM2": _value_input(args[1], ctx, None, 4),
                },
            )
        if name in ("add", "sub", "mul", "div"):
            self._arity(name, args, 2, node, ctx)
            opcode = {
                "add": "operator_add",
                "sub": "operator_subtract",
                "mul": "operator_multiply",
                "div": "operator_divide",
            }[name]
            return self._operator_block(
                ctx, parent, opcode,
                {
                    "NUM1": _value_input(args[0], ctx, None, 4),
                    "NUM2": _value_input(args[1], ctx, None, 4),
                },
            )
        if name in ("eq", "lt", "gt", "le", "ge", "and_", "or_", "not_"):
            if name in ("and_", "or_"):
                self._arity(name, args, 2, node, ctx)
                return self._operator_block(
                    ctx, parent, "operator_and" if name == "and_" else "operator_or",
                    {
                        "OPERAND1": _bool_input(args[0], ctx, None),
                        "OPERAND2": _bool_input(args[1], ctx, None),
                    },
                )
            if name == "not_":
                self._arity(name, args, 1, node, ctx)
                return self._operator_block(
                    ctx, parent, "operator_not",
                    {"OPERAND": _bool_input(args[0], ctx, None)},
                )
            self._arity(name, args, 2, node, ctx)
            left, right = args
            if name == "eq":
                return self._operator_block(
                    ctx, parent, "operator_equals",
                    {
                        "OPERAND1": _value_input(left, ctx, None, 10),
                        "OPERAND2": _value_input(right, ctx, None, 10),
                    },
                )
            if name == "lt":
                return self._operator_block(
                    ctx, parent, "operator_lt",
                    {
                        "OPERAND1": _value_input(left, ctx, None, 10),
                        "OPERAND2": _value_input(right, ctx, None, 10),
                    },
                )
            if name == "gt":
                return self._operator_block(
                    ctx, parent, "operator_gt",
                    {
                        "OPERAND1": _value_input(left, ctx, None, 10),
                        "OPERAND2": _value_input(right, ctx, None, 10),
                    },
                )
            expr = BinOp(node.line, node.col, ">" if name == "le" else "<", left, right)
            return self._negated_comparison(expr, "operator_gt" if name == "le" else "operator_lt", parent, ctx)
        ctx.fail(
            node,
            f"unknown scratch function '{name}' (supported: "
            + ", ".join(sorted(_SCRATCH_NAMES))
            + ")",
        )

    def _arity(self, name: str, args: list[Expr], count: int, node: Node, ctx: Context) -> None:
        if len(args) != count:
            ctx.fail(node, f"scratch.{name} takes {count} argument(s), got {len(args)}")

    # -- statement calls ----------------------------------------------
    def compile_call_statement(
        self, call: Expr, parent: Optional[str], ctx: Context
    ) -> Any:
        if isinstance(call, MethodCall):
            return self._compile_method_statement(call, parent, ctx)
        if not isinstance(call, Call):
            ctx.fail(call, "unsupported statement")
        func = call.func
        if isinstance(func, FieldAccess) and isinstance(func.obj, Name):
            if func.obj.name == "scratch":
                return self._compile_scratch_statement(
                    func.name, call.args, call, parent, ctx
                )
            if func.obj.name == "table":
                return self._compile_table_statement(
                    func.name, call.args, call, parent, ctx
                )
            if func.obj.name == "math":
                ctx.fail(call, f"math.{func.name} cannot be used as a statement")
        if isinstance(func, Name):
            if func.name == "print":
                ctx.fail(call, "print is not supported in a Scratch project")
            ctx.fail(
                call,
                f"unknown function '{func.name}' (only scratch.* functions are supported)",
            )
        ctx.fail(call, "unsupported function call")

    def _compile_method_statement(
        self, call: MethodCall, parent: Optional[str], ctx: Context
    ) -> str:
        target = _require_target(call.obj, ctx)
        if call.name in ctx.target.procedures:
            if target.target_spec is not ctx.target:
                ctx.fail(
                    call,
                    f"custom block '{call.name}' can only be called on the "
                    "current target",
                )
            proc = ctx.target.procedures[call.name]
            return self._compile_procedure_call(proc, call.args, parent, ctx, call)
        spec = METHODS.get(call.name)
        if spec is None:
            known = sorted(set(METHODS) | set(ctx.target.procedures))
            ctx.fail(
                call,
                f"unknown method '{call.name}' (known: " + ", ".join(known) + ")",
            )
        if spec.kind != "command":
            ctx.fail(
                call,
                f"method '{call.name}' is a reporter and cannot be used as a statement",
            )
        ref = self._build_method(spec, target, call.args, parent, ctx, call)
        return ref.block_id

    def _compile_table_statement(
        self,
        name: str,
        args: list[Expr],
        node: Node,
        parent: Optional[str],
        ctx: Context,
    ) -> str:
        if name == "insert":
            if len(args) not in (2, 3):
                ctx.fail(node, "table.insert takes (list, value) or (list, index, value)")
            listobj = self._listobj(args[0], ctx)
            if listobj is None:
                ctx.fail(args[0], "table.insert expects a Scratch list as its first argument")
            binding = listobj.list_binding
            if len(args) == 2:
                block_id = self._add(
                    ctx,
                    "data_addtolist",
                    parent,
                    fields={"LIST": [binding.name, binding.id]},
                )
                ctx.builder.set_inputs(
                    block_id, {"ITEM": _value_input(args[1], ctx, block_id, 10)}
                )
                return block_id
            block_id = self._add(
                ctx,
                "data_insertatlist",
                parent,
                fields={"LIST": [binding.name, binding.id]},
            )
            ctx.builder.set_inputs(
                block_id,
                {
                    "INDEX": _value_input(args[1], ctx, block_id, 4),
                    "ITEM": _value_input(args[2], ctx, block_id, 10),
                },
            )
            return block_id
        if name == "remove":
            if len(args) not in (1, 2):
                ctx.fail(node, "table.remove takes (list) or (list, index)")
            listobj = self._listobj(args[0], ctx)
            if listobj is None:
                ctx.fail(args[0], "table.remove expects a Scratch list as its first argument")
            binding = listobj.list_binding
            block_id = self._add(
                ctx,
                "data_deleteoflist",
                parent,
                fields={"LIST": [binding.name, binding.id]},
            )
            if len(args) == 1:
                length_id = self._add(ctx, "data_lengthoflist", block_id)
                ctx.builder.blocks[length_id]["fields"] = {
                    "LIST": [binding.name, binding.id]
                }
                index_input: list[Any] = [3, length_id, [4, ""]]
            else:
                index_input = _value_input(args[1], ctx, block_id, 4)
            ctx.builder.set_inputs(block_id, {"INDEX": index_input})
            return block_id
        if name == "concat":
            ctx.fail(
                node,
                "table.concat is not supported as a statement; assign "
                "scratch.list_contents(list) or build the string with ..",
            )
        ctx.fail(node, f"table.{name} is not supported by the compiler")

    # -- callbacks -----------------------------------------------------
    def _callback_body(
        self,
        fn: Expr,
        parent: Optional[str],
        ctx: Context,
        what: str,
        *,
        strip_yield: bool = False,
    ) -> Optional[str]:
        if not isinstance(fn, FunctionExpr):
            ctx.fail(fn, f"{what} must be a function expression")
        if len(fn.params) > 1:
            ctx.fail(fn, f"{what} takes at most one target parameter")
        ctx.push_scope()
        if fn.params:
            ctx.bind(fn.params[0].name, TargetBinding(ctx.target, is_self=True))
        try:
            return self.compile_sequence(
                fn.body, parent, ctx, strip_yield=strip_yield
            )
        finally:
            ctx.pop_scope()

    def _condition_fn(self, fn: Expr, ctx: Context, what: str) -> Expr:
        if not isinstance(fn, FunctionExpr):
            ctx.fail(fn, f"{what} must be a function expression")
        if len(fn.params) > 1:
            ctx.fail(fn, f"{what} takes at most one target parameter")
        if fn.body.stats:
            ctx.fail(fn, f"{what} must contain exactly 'return <condition>'")
        if fn.body.ret is None or len(fn.body.ret.exprs) != 1:
            ctx.fail(fn, f"{what} must contain exactly 'return <condition>'")
        return fn.body.ret.exprs[0]

    # -- legacy scratch statements -------------------------------------
    def _compile_scratch_statement(
        self,
        name: str,
        args: list[Expr],
        node: Node,
        parent: Optional[str],
        ctx: Context,
    ) -> Any:
        if name in ("set", "change", "show_variable", "hide_variable"):
            return self._compile_data_statement(name, args, node, parent, ctx)
        if name in (
            "list_add",
            "list_delete",
            "list_delete_all",
            "list_insert",
            "list_replace",
            "list_set",
        ):
            return self._compile_list_statement(name, args, node, parent, ctx)
        if name == "repeat_":
            if len(args) != 2:
                ctx.fail(node, "scratch.repeat_ takes (times, body)")
            block_id = self._add(ctx, "control_repeat", parent)
            inputs = {"TIMES": _value_input(args[0], ctx, block_id, 4)}
            sub = self._callback_body(args[1], block_id, ctx, "repeat_ body", strip_yield=True)
            if sub is not None:
                inputs["SUBSTACK"] = [2, sub]
            ctx.builder.set_inputs(block_id, inputs)
            return block_id
        if name == "forever":
            if len(args) != 1:
                ctx.fail(node, "scratch.forever takes a body")
            block_id = self._add(ctx, "control_forever", parent)
            sub = self._callback_body(args[0], block_id, ctx, "forever body", strip_yield=True)
            if sub is not None:
                ctx.builder.set_inputs(block_id, {"SUBSTACK": [2, sub]})
            return block_id
        if name == "repeat_until":
            if len(args) != 2:
                ctx.fail(node, "scratch.repeat_until takes (condition, body)")
            cond = self._condition_fn(args[0], ctx, "repeat_until condition")
            block_id = self._add(ctx, "control_repeat_until", parent)
            inputs = {"CONDITION": _bool_input(cond, ctx, block_id)}
            sub = self._callback_body(args[1], block_id, ctx, "repeat_until body", strip_yield=True)
            if sub is not None:
                inputs["SUBSTACK"] = [2, sub]
            ctx.builder.set_inputs(block_id, inputs)
            return block_id
        if name == "wait_until":
            if len(args) != 1:
                ctx.fail(node, "scratch.wait_until takes a condition")
            cond = self._condition_fn(args[0], ctx, "wait_until condition")
            block_id = self._add(ctx, "control_wait_until", parent)
            ctx.builder.set_inputs(
                block_id, {"CONDITION": _bool_input(cond, ctx, block_id)}
            )
            return block_id
        if name == "while_":
            if len(args) != 2:
                ctx.fail(node, "scratch.while_ takes (condition, body)")
            cond = self._condition_fn(args[0], ctx, "while_ condition")
            block_id = self._add(ctx, "control_while", parent)
            inputs = {"CONDITION": _bool_input(cond, ctx, block_id)}
            sub = self._callback_body(args[1], block_id, ctx, "while_ body", strip_yield=True)
            if sub is not None:
                inputs["SUBSTACK"] = [2, sub]
            ctx.builder.set_inputs(block_id, inputs)
            return block_id
        if name == "for_each":
            if len(args) != 3:
                ctx.fail(node, "scratch.for_each takes (variable, list, body)")
            variable_name = _const_string(args[0], ctx, "for_each variable")
            list_name = _const_string(args[1], ctx, "for_each list")
            binding = self._legacy_list(list_name, False, node, ctx)
            var_binding = ctx.ensure_named_var(variable_name)
            block_id = self._add(ctx, "control_for_each", parent)
            length_id = self._add(ctx, "data_lengthoflist", block_id)
            ctx.builder.blocks[length_id]["fields"] = {
                "LIST": [binding.name, binding.id]
            }
            inputs: dict[str, Any] = {"VALUE": [3, length_id, [4, ""]]}
            sub = self._callback_body(args[2], block_id, ctx, "for_each body", strip_yield=True)
            if sub is not None:
                inputs["SUBSTACK"] = [2, sub]
            ctx.builder.set_inputs(block_id, inputs)
            ctx.builder.blocks[block_id]["fields"] = {
                "VARIABLE": [var_binding.name, var_binding.id]
            }
            return block_id
        if name == "if_":
            if len(args) != 2:
                ctx.fail(node, "scratch.if_ takes (condition, body)")
            block_id = self._add(ctx, "control_if", parent)
            inputs = {"CONDITION": _bool_input(args[0], ctx, block_id)}
            sub = self._callback_body(args[1], block_id, ctx, "if_ body")
            if sub is not None:
                inputs["SUBSTACK"] = [2, sub]
            ctx.builder.set_inputs(block_id, inputs)
            return block_id
        if name == "if_else":
            if len(args) != 3:
                ctx.fail(node, "scratch.if_else takes (condition, then_body, else_body)")
            block_id = self._add(ctx, "control_if_else", parent)
            inputs = {"CONDITION": _bool_input(args[0], ctx, block_id)}
            then_id = self._callback_body(args[1], block_id, ctx, "if_else then body")
            else_id = self._callback_body(args[2], block_id, ctx, "if_else else body")
            if then_id is not None:
                inputs["SUBSTACK"] = [2, then_id]
            if else_id is not None:
                inputs["SUBSTACK2"] = [2, else_id]
            ctx.builder.set_inputs(block_id, inputs)
            return block_id
        if name == "call":
            if not args:
                ctx.fail(node, "scratch.call takes a procedure key")
            key = _const_string(args[0], ctx, "procedure key")
            proc = ctx.target.procedures.get(key)
            if proc is None:
                ctx.fail(
                    args[0],
                    f"unknown procedure '{key}' on target '{ctx.target.name}'",
                )
            return self._compile_procedure_call(proc, args[1:], parent, ctx, node)
        if name == "wait":
            if len(args) != 1:
                ctx.fail(node, "scratch.wait takes one duration")
            block_id = self._add(ctx, "control_wait", parent)
            ctx.builder.set_inputs(
                block_id, {"DURATION": _value_input(args[0], ctx, block_id, 4)}
            )
            return block_id
        if name in ("broadcast", "broadcast_and_wait"):
            if len(args) != 1:
                ctx.fail(node, f"scratch.{name} takes one message")
            block_id = self._add(
                ctx,
                "event_broadcast" if name == "broadcast" else "event_broadcastandwait",
                parent,
            )
            ctx.builder.set_inputs(
                block_id, {"BROADCAST_INPUT": _broadcast_menu_input(args[0], ctx, block_id)}
            )
            return block_id
        if name in ("stop_all", "stop_this_script", "stop_other_scripts"):
            if args:
                ctx.fail(node, f"scratch.{name} takes no arguments")
            option = {
                "stop_all": "all",
                "stop_this_script": "this script",
                "stop_other_scripts": "other scripts",
            }[name]
            block_id = self._add(
                ctx,
                "control_stop",
                parent,
                fields={"STOP_OPTION": [option, None]},
            )
            if option == "other scripts":
                ctx.builder.blocks[block_id]["mutation"] = {
                    "tagName": "mutation",
                    "children": [],
                    "hasnext": "true",
                }
            return block_id
        if name == "reset_timer":
            if args:
                ctx.fail(node, "scratch.reset_timer takes no arguments")
            return self._add(ctx, "sensing_resettimer", parent)
        if name == "yield":
            if args:
                ctx.fail(node, "scratch.yield takes no arguments")
            if ctx.current_proc is not None and ctx.current_proc.warp:
                # Warp procedures are not allowed to yield; emitting a wait
                # here would spin forever inside the 500 ms warp budget.
                return None
            block_id = self._add(ctx, "control_wait", parent)
            ctx.builder.set_inputs(block_id, {"DURATION": _prim_input("0", 4)})
            return block_id
        if name in ("noop", "unsupported"):
            return self._compile_noop(name, args, node, parent, ctx)
        if name == "debug":
            ctx.fail(node, "scratch.debug is not supported by the compiler")
        # Functional method form: scratch.move(self, n) or scratch.move(n).
        spec = METHODS.get(name)
        if spec is not None:
            if spec.kind != "command":
                ctx.fail(node, f"scratch.{name} is a reporter and cannot be used as a statement")
            target = self._current_target_ref(ctx)
            call_args = args
            if len(args) == len(spec.args) + 1:
                target_ref = _target_ref(args[0], ctx)
                if target_ref is not None:
                    target = target_ref
                    call_args = args[1:]
            ref = self._build_method(spec, target, call_args, parent, ctx, node)
            return ref.block_id
        ctx.fail(
            node,
            f"unknown scratch statement '{name}' (supported: "
            + ", ".join(sorted(_SCRATCH_STATEMENT_NAMES))
            + ")",
        )

    def _compile_noop(
        self,
        name: str,
        args: list[Expr],
        node: Node,
        parent: Optional[str],
        ctx: Context,
    ) -> Optional[str]:
        if not args:
            if name == "noop":
                return None
            ctx.fail(node, "scratch.unsupported requires a literal opcode")
        opcode = _const_string(args[0], ctx, "opcode")
        if opcode in LEGACY_NOOP_OPCODES:
            return self._add(ctx, opcode, parent)
        ctx.fail(
            args[0],
            f"cannot compile unsupported block opcode '{opcode}' back into Scratch",
        )

    # -- data statements ----------------------------------------------
    def _compile_data_statement(
        self,
        name: str,
        args: list[Expr],
        node: Node,
        parent: Optional[str],
        ctx: Context,
    ) -> str:
        if name in ("set", "change"):
            stripped, global_scope = self._with_global(args, 2, node, ctx)
            var_name = _const_string(stripped[0], ctx, "variable name")
            binding = self._legacy_var(var_name, global_scope, node, ctx)
            block_id = self._add(
                ctx,
                "data_setvariableto" if name == "set" else "data_changevariableby",
                parent,
                fields={"VARIABLE": [binding.name, binding.id]},
            )
            ctx.builder.set_inputs(
                block_id, {"VALUE": _value_input(stripped[1], ctx, block_id, 10)}
            )
            return block_id
        stripped, global_scope = self._with_global(args, 1, node, ctx)
        var_name = _const_string(stripped[0], ctx, "variable name")
        binding = self._legacy_var(var_name, global_scope, node, ctx)
        return self._add(
            ctx,
            "data_showvariable" if name == "show_variable" else "data_hidevariable",
            parent,
            fields={"VARIABLE": [binding.name, binding.id]},
        )

    def _compile_list_statement(
        self,
        name: str,
        args: list[Expr],
        node: Node,
        parent: Optional[str],
        ctx: Context,
    ) -> str:
        if name == "list_delete_all":
            binding, _rest = self._list_and_rest(args, 1, node, ctx)
            return self._add(
                ctx,
                "data_deletealloflist",
                parent,
                fields={"LIST": [binding.name, binding.id]},
            )
        if name == "list_add":
            binding, rest = self._list_and_rest(args, 2, node, ctx)
            block_id = self._add(
                ctx,
                "data_addtolist",
                parent,
                fields={"LIST": [binding.name, binding.id]},
            )
            ctx.builder.set_inputs(
                block_id, {"ITEM": _value_input(rest[0], ctx, block_id, 10)}
            )
            return block_id
        if name == "list_delete":
            binding, rest = self._list_and_rest(args, 2, node, ctx)
            block_id = self._add(
                ctx,
                "data_deleteoflist",
                parent,
                fields={"LIST": [binding.name, binding.id]},
            )
            ctx.builder.set_inputs(
                block_id, {"INDEX": _value_input(rest[0], ctx, block_id, 4)}
            )
            return block_id
        if name == "list_set":
            binding, rest = self._list_and_rest(args, 3, node, ctx)
            block_id = self._add(
                ctx,
                "data_replaceitemoflist",
                parent,
                fields={"LIST": [binding.name, binding.id]},
            )
            inputs = {
                "INDEX": _value_input(rest[0], ctx, block_id, 4),
                "ITEM": _value_input(rest[1], ctx, block_id, 10),
            }
            ctx.builder.set_inputs(block_id, inputs)
            return block_id
        if name in ("list_insert", "list_replace"):
            binding, rest = self._list_and_rest(args, 3, node, ctx)
            block_id = self._add(
                ctx,
                "data_insertatlist" if name == "list_insert" else "data_replaceitemoflist",
                parent,
                fields={"LIST": [binding.name, binding.id]},
            )
            inputs = {
                "INDEX": _value_input(rest[0], ctx, block_id, 4),
                "ITEM": _value_input(rest[1], ctx, block_id, 10),
            }
            ctx.builder.set_inputs(block_id, inputs)
            return block_id
        ctx.fail(node, f"unknown list statement '{name}'")

    # -- procedure calls ----------------------------------------------
    def _compile_procedure_call(
        self,
        proc: ProcedureSpec,
        args: list[Expr],
        parent: Optional[str],
        ctx: Context,
        node: Node,
    ) -> str:
        if len(args) > len(proc.params):
            ctx.fail(
                node,
                f"procedure '{proc.key}' takes at most {len(proc.params)} "
                f"argument(s), got {len(args)}",
            )
        block_id = self._add(ctx, "procedures_call", parent)
        mutation = {
            "tagName": "mutation",
            "children": [],
            "proccode": proc.proccode,
            "argumentids": json.dumps(proc.argument_ids),
            "warp": "false",
        }
        ctx.builder.blocks[block_id]["mutation"] = mutation
        inputs: dict[str, Any] = {}
        for index, arg_expr in enumerate(args):
            param = proc.params[index]
            key = proc.argument_ids[index]
            if param.type == "boolean":
                inputs[key] = _bool_input(arg_expr, ctx, block_id)
            else:
                inputs[key] = _value_input(arg_expr, ctx, block_id, 4)
        ctx.builder.set_inputs(block_id, inputs)
        return block_id

    # -- hats, procedures and targets ---------------------------------
    def _bind_target_scope(
        self, ctx: Context, body: FunctionExpr, target: TargetSpec
    ) -> None:
        ctx.bind("self", TargetBinding(target, is_self=True))
        ctx.bind("stage", TargetBinding(ctx.project.stage, is_self=False))
        if body.params:
            ctx.bind(body.params[0].name, TargetBinding(target, is_self=True))

    def compile_script(
        self, script: ScriptSpec, target: TargetSpec, ctx: Context, index: int
    ) -> None:
        opcode = HAT_OPCODES[script.hat]
        hat_id = ctx.builder.add(
            opcode,
            None,
            top_level=True,
            x=0,
            y=index * 400,
        )
        fields: dict[str, Any] = {}
        inputs: dict[str, Any] = {}
        args = script.args
        if script.hat == "when_key_pressed":
            key = _const_string(args[0], ctx, "key")
            fields["KEY_OPTION"] = [key, None]
        elif script.hat == "when_broadcast":
            name = _const_string(args[0], ctx, "broadcast name")
            canonical, broadcast_id = ctx.broadcast_for(name)
            fields["BROADCAST_OPTION"] = [canonical, broadcast_id]
        elif script.hat == "when_backdrop_switches_to":
            name = _const_string(args[0], ctx, "backdrop name")
            fields["BACKDROP"] = [name, None]
        elif script.hat == "when_greater_than":
            which = _const_string(args[0], ctx, "when_greater_than option")
            if which.lower() not in ("timer", "loudness"):
                ctx.fail(args[0], "when_greater_than expects 'timer' or 'loudness'")
            fields["WHENGREATERTHANMENU"] = [which.lower(), None]
            inputs["VALUE"] = _value_input(args[1], ctx, hat_id, 4)
        ctx.builder.blocks[hat_id]["fields"] = fields
        ctx.builder.blocks[hat_id]["inputs"] = inputs

        ctx.current_proc = None
        ctx.push_scope()
        self._bind_target_scope(ctx, script.body, target)
        try:
            first = self.compile_sequence(
                script.body.body, hat_id, ctx, new_scope=False, terminal_return=True
            )
        finally:
            ctx.pop_scope()
        if first is not None:
            ctx.builder.blocks[hat_id]["next"] = first

    def compile_procedure_definition(
        self,
        proc: ProcedureSpec,
        target: TargetSpec,
        ctx: Context,
        index: int,
    ) -> None:
        def_id = ctx.builder.add(
            "procedures_definition",
            None,
            top_level=True,
            x=0,
            y=index * 400,
        )
        argument_shadow_ids: list[str] = []
        prototype_inputs: dict[str, Any] = {}
        for param, arg_id in zip(proc.params, proc.argument_ids):
            opcode = (
                "argument_reporter_boolean"
                if param.type == "boolean"
                else "argument_reporter_string_number"
            )
            shadow_id = ctx.builder.add(
                opcode,
                None,
                fields={"VALUE": [param.name, None]},
                shadow=True,
            )
            argument_shadow_ids.append(shadow_id)
            prototype_inputs[arg_id] = [1, shadow_id]
        prototype_id = ctx.builder.add(
            "procedures_prototype",
            def_id,
            inputs=prototype_inputs,
            shadow=True,
            mutation={
                "tagName": "mutation",
                "children": [],
                "proccode": proc.proccode,
                "argumentids": json.dumps(proc.argument_ids),
                "argumentnames": json.dumps([p.name for p in proc.params]),
                "argumentdefaults": json.dumps([p.default for p in proc.params]),
                "argumenttypes": json.dumps([p.type for p in proc.params]),
                "warp": "true" if proc.warp else "false",
            },
        )
        for shadow_id in argument_shadow_ids:
            ctx.builder.blocks[shadow_id]["parent"] = prototype_id
        ctx.builder.blocks[def_id]["inputs"] = {"custom_block": [1, prototype_id]}

        body = proc.body
        ctx.current_proc = proc
        ctx.push_scope()
        ctx.bind("self", TargetBinding(target, is_self=True))
        ctx.bind("stage", TargetBinding(ctx.project.stage, is_self=False))
        offset = 0
        if len(body.params) == len(proc.params) + 1:
            offset = 1
        elif len(body.params) <= len(proc.params):
            if body.params and body.params[0].name in ("self", "stage"):
                offset = 1
        if offset:
            ctx.bind(body.params[0].name, TargetBinding(target, is_self=True))
        for body_param, spec_param in zip(body.params[offset:], proc.params):
            binding = ParamBinding(spec_param.name, spec_param.type)
            ctx.bind(body_param.name, binding)
            if spec_param.name != body_param.name:
                ctx.bind(spec_param.name, binding)
        try:
            first = self.compile_sequence(
                body.body, def_id, ctx, new_scope=False, terminal_return=True
            )
        finally:
            ctx.pop_scope()
            ctx.current_proc = None
        if first is not None:
            ctx.builder.blocks[def_id]["next"] = first

    def compile_target(self, target: TargetSpec) -> None:
        builder = BlockBuilder()
        ctx = Context(
            self.project,
            target,
            builder,
            self.env,
            path=self.path,
            optimize=self.optimize,
            warnings=self.warnings,
            broadcasts=self.broadcasts,
        )
        ctx.compiler = self
        for index, proc in enumerate(target.procedures.values()):
            self.compile_procedure_definition(proc, target, ctx, index)
        offset = len(target.procedures)
        for index, script in enumerate(target.scripts):
            self.compile_script(script, target, ctx, offset + index)
        self.compiled[id(target)] = builder.blocks

    # -- emission ------------------------------------------------------
    def emit_project(self) -> dict[str, Any]:
        assets = AssetManager(self.assets_dir)
        stage = self.project.stage
        sprites = sorted(
            enumerate(self.project.sprites),
            key=lambda item: (item[1].layer_order, item[0]),
        )
        targets_json: list[dict[str, Any]] = []
        targets_json.append(self._target_json(stage, assets, layer_order=0))
        for layer, (_original_index, sprite) in enumerate(sprites, start=1):
            targets_json.append(self._target_json(sprite, assets, layer_order=layer))
        extensions: list[str] = []
        for target_json in targets_json:
            for block in target_json["blocks"].values():
                if isinstance(block, dict) and block.get("opcode", "").startswith("pen_"):
                    if "pen" not in extensions:
                        extensions.append("pen")
        meta: dict[str, Any] = {
            "semver": "3.0.0",
            "vm": "0.2.0",
            "agent": "s2l-lua-to-sb3",
        }
        if self.project.fps != 30:
            meta["fps"] = self.project.fps
        project_json: dict[str, Any] = {
            "targets": targets_json,
            "monitors": [],
            "extensions": extensions,
            "meta": meta,
        }
        validate_project(project_json)
        return {
            "project": project_json,
            "assets": assets.files,
            "warnings": self.warnings,
        }

    def _target_json(
        self, target: TargetSpec, assets: "AssetManager", *, layer_order: int
    ) -> dict[str, Any]:
        costumes_json: list[dict[str, Any]] = []
        for index, costume in enumerate(target.costumes, start=1):
            data, data_format, asset_id, md5ext = assets.costume(
                costume, target, index
            )
            costumes_json.append(
                {
                    "name": costume.name,
                    "bitmapResolution": costume.resolution,
                    "dataFormat": data_format,
                    "assetId": asset_id,
                    "md5ext": md5ext,
                    "rotationCenterX": costume.cx,
                    "rotationCenterY": costume.cy,
                }
            )
        if not costumes_json:
            placeholder = CostumeSpec(
                name="backdrop1" if target.is_stage else "costume1",
                asset="",
                resolution=1,
                cx=0,
                cy=0,
            )
            data, data_format, asset_id, md5ext = assets.costume(
                placeholder, target, 1
            )
            costumes_json.append(
                {
                    "name": placeholder.name,
                    "bitmapResolution": 1,
                    "dataFormat": data_format,
                    "assetId": asset_id,
                    "md5ext": md5ext,
                    "rotationCenterX": 0,
                    "rotationCenterY": 0,
                }
            )
        sounds_json: list[dict[str, Any]] = []
        for index, sound in enumerate(target.sounds, start=1):
            data_format, asset_id, md5ext, rate, sample_count = assets.sound(
                sound, target, index
            )
            sounds_json.append(
                {
                    "name": sound.name,
                    "assetId": asset_id,
                    "dataFormat": data_format,
                    "md5ext": md5ext,
                    "rate": rate,
                    "sampleCount": sample_count,
                }
            )
        current_costume = target.current_costume
        if current_costume < 0 or current_costume >= len(costumes_json):
            current_costume = 0
        variables = {
            spec.id: [spec.name, spec.value] for spec in target.variables.values()
        }
        lists = {
            spec.id: [spec.name, list(spec.items)] for spec in target.lists.values()
        }
        blocks = self.compiled.get(id(target), {})
        target_json: dict[str, Any] = {
            "isStage": target.is_stage,
            "name": target.name,
            "variables": variables,
            "lists": lists,
            "broadcasts": (
                {self.broadcasts.ids[name.lower()]: name for name in self.broadcasts.names}
                if target.is_stage
                else {}
            ),
            "blocks": blocks,
            "comments": {},
            "currentCostume": current_costume,
            "costumes": costumes_json,
            "sounds": sounds_json,
            "volume": target.volume,
            "layerOrder": layer_order,
        }
        if target.is_stage:
            target_json["tempo"] = target.tempo
            target_json["videoTransparency"] = 50
            target_json["videoState"] = "off"
            target_json["textToSpeechLanguage"] = None
        else:
            target_json["visible"] = target.visible
            target_json["x"] = target.x
            target_json["y"] = target.y
            target_json["size"] = target.size
            target_json["direction"] = target.direction
            target_json["draggable"] = target.draggable
            target_json["rotationStyle"] = target.rotation_style
        return target_json


# ---------------------------------------------------------------------------
# Small helpers referenced by the compiler
# ---------------------------------------------------------------------------


@dataclass
class _ListItemExpr(Expr):
    binding: Any = None
    index: Expr = field(default_factory=lambda: NilLit(0, 0))


def _describe_expr(expr: Expr) -> str:
    if isinstance(expr, Name):
        return expr.name
    if isinstance(expr, FieldAccess):
        return f"{_describe_expr(expr.obj)}.{expr.name}"
    if isinstance(expr, Index):
        return f"{_describe_expr(expr.obj)}[...]"
    if isinstance(expr, Call):
        return f"{_describe_expr(expr.func)}(...)"
    if isinstance(expr, MethodCall):
        return f"{_describe_expr(expr.obj)}:{expr.name}(...)"
    if isinstance(expr, NumberLit):
        return lua_tostring_number(expr.value)
    if isinstance(expr, StringLit):
        return repr(expr.value)
    if isinstance(expr, BinOp):
        return f"({_describe_expr(expr.left)} {expr.op} {_describe_expr(expr.right)})"
    if isinstance(expr, UnOp):
        return f"{expr.op}{_describe_expr(expr.operand)}"
    if isinstance(expr, Table):
        return "{...}"
    if isinstance(expr, FunctionExpr):
        return "function"
    return type(expr).__name__


_SCRATCH_NAMES = {
    "x",
    "y",
    "direction",
    "size",
    "costume_number",
    "costume_name",
    "backdrop_number",
    "backdrop_name",
    "volume",
    "get",
    "list_item",
    "list_index_of",
    "list_length",
    "list_contains",
    "list_contents",
    "list_set",
    "of",
    "answer",
    "mouse_down",
    "mouse_x",
    "mouse_y",
    "timer",
    "loudness",
    "username",
    "days_since_2000",
    "current",
    "key_pressed",
    "bool",
    "sprite",
    "touching",
    "touching_color",
    "color_touching_color",
    "distance_to",
    "random",
    "round",
    "mathop",
    "abs",
    "floor",
    "ceil",
    "ceiling",
    "sqrt",
    "sin",
    "cos",
    "tan",
    "asin",
    "acos",
    "atan",
    "ln",
    "log",
    "exp",
    "pow10",
    "letter_of",
    "length",
    "contains",
    "join",
    "mod",
    "add",
    "sub",
    "mul",
    "div",
    "eq",
    "lt",
    "gt",
    "le",
    "ge",
    "and_",
    "or_",
    "not_",
}

_SCRATCH_STATEMENT_NAMES = {
    "set",
    "change",
    "show_variable",
    "hide_variable",
    "list_add",
    "list_delete",
    "list_delete_all",
    "list_insert",
    "list_replace",
    "repeat_",
    "forever",
    "repeat_until",
    "wait_until",
    "while_",
    "for_each",
    "if_",
    "if_else",
    "call",
    "wait",
    "broadcast",
    "broadcast_and_wait",
    "stop_all",
    "stop_this_script",
    "stop_other_scripts",
    "yield",
    "reset_timer",
    "noop",
    "unsupported",
    "debug",
    "create_clone",
    "delete_clone",
    "delete_this_clone",
} | {name for name, spec in METHODS.items() if spec.kind == "command"}

LEGACY_NOOP_OPCODES = {
    "motion_scroll_right",
    "motion_scroll_up",
    "motion_align_scene",
    "motion_xscroll",
    "motion_yscroll",
    "looks_changestretchby",
    "looks_setstretchto",
    "sensing_userid",
    "control_all_at_once",
}


# ---------------------------------------------------------------------------
# Assets
# ---------------------------------------------------------------------------

IMAGE_FORMATS = {"svg", "png", "jpeg", "jpg", "bmp", "gif"}
SOUND_FORMATS = {"wav", "wave", "mp3"}

_SVG_1X1 = (
    '<svg xmlns="http://www.w3.org/2000/svg" version="1.1" width="1" height="1" '
    'viewBox="0 0 1 1"><rect width="1" height="1" fill="#ffffff"/></svg>'
)


def _png_chunk(kind: bytes, data: bytes) -> bytes:
    return (
        struct.pack(">I", len(data))
        + kind
        + data
        + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    )


def _png_1x1() -> bytes:
    header = struct.pack(">IIBBBBB", 1, 1, 8, 6, 0, 0, 0)
    raw = b"\x00\xff\xff\xff\xff"
    return (
        b"\x89PNG\r\n\x1a\n"
        + _png_chunk(b"IHDR", header)
        + _png_chunk(b"IDAT", zlib.compress(raw, 9))
        + _png_chunk(b"IEND", b"")
    )


def _wav_silent(rate: int = 44100) -> bytes:
    rate = max(1, min(rate, 192000))
    return struct.pack(
        "<4sI4s4sIHHIIHH4sI",
        b"RIFF",
        36,
        b"WAVE",
        b"fmt ",
        16,
        1,
        1,
        rate,
        rate * 2,
        2,
        16,
        b"data",
        0,
    )


def _probe_wav(data: bytes) -> tuple[Optional[int], Optional[int]]:
    if len(data) < 12 or data[:4] != b"RIFF" or data[8:12] != b"WAVE":
        return None, None
    offset = 12
    rate: Optional[int] = None
    channels = 1
    bits = 16
    sample_count: Optional[int] = None
    while offset + 8 <= len(data):
        chunk_id = data[offset : offset + 4]
        size = struct.unpack("<I", data[offset + 4 : offset + 8])[0]
        body = data[offset + 8 : offset + 8 + size]
        if chunk_id == b"fmt " and len(body) >= 16:
            _audio_format, channels, rate = struct.unpack("<HHI", body[:8])
            bits = struct.unpack("<H", body[14:16])[0]
        elif chunk_id == b"data":
            sample_count = size // max(1, channels * max(1, bits // 8))
        offset += 8 + size + (size & 1)
    return rate, sample_count


class AssetManager:
    def __init__(self, assets_dir: Optional[str]) -> None:
        self.assets_dir = assets_dir
        self.files: dict[str, bytes] = {}

    def _read_asset(self, name: str) -> Optional[bytes]:
        if not self.assets_dir:
            return None
        base_name = os.path.basename(name)
        candidates = [
            os.path.join(self.assets_dir, base_name),
            os.path.join(self.assets_dir, "assets", base_name),
            os.path.join(self.assets_dir, name),
        ]
        for path in candidates:
            if os.path.isfile(path):
                with open(path, "rb") as handle:
                    return handle.read()
        return None

    def _store(self, data: bytes, data_format: str) -> tuple[str, str]:
        digest = hashlib.md5(data).hexdigest()
        md5ext = f"{digest}.{data_format}"
        self.files[md5ext] = data
        return digest, md5ext

    @staticmethod
    def _extension(name: str) -> str:
        if "." not in name:
            return ""
        return name.rsplit(".", 1)[1].lower()

    def costume(
        self, spec: CostumeSpec, target: TargetSpec, index: int
    ) -> tuple[bytes, str, str, str]:
        asset_name = os.path.basename(spec.asset) if spec.asset else ""
        source_format = spec.data_format or self._extension(asset_name)
        data = self._read_asset(spec.asset) if spec.asset else None
        if data is not None:
            data_format = source_format or "svg"
            if data_format not in IMAGE_FORMATS:
                raise CompileError(
                    f"unsupported costume format '.{data_format}' for "
                    f"costume '{spec.name}'",
                    path=None,
                    line=spec.line,
                    col=spec.col,
                )
        else:
            if source_format == "png":
                data = _png_1x1()
                data_format = "png"
            else:
                data = _SVG_1X1.encode("utf-8")
                data_format = "svg"
        asset_id, md5ext = self._store(data, data_format)
        return data, data_format, asset_id, md5ext

    def sound(
        self, spec: SoundSpec, target: TargetSpec, index: int
    ) -> tuple[str, str, str, int, int]:
        asset_name = os.path.basename(spec.asset) if spec.asset else ""
        source_format = spec.data_format or self._extension(asset_name)
        data = self._read_asset(spec.asset) if spec.asset else None
        if data is not None:
            data_format = source_format or "wav"
            if data_format not in SOUND_FORMATS:
                raise CompileError(
                    f"unsupported sound format '.{data_format}' for sound "
                    f"'{spec.name}'",
                    path=None,
                    line=spec.line,
                    col=spec.col,
                )
            rate = spec.rate
            sample_count = spec.sample_count
            if (rate is None or sample_count is None) and data_format in ("wav", "wave"):
                probed_rate, probed_count = _probe_wav(data)
                if rate is None:
                    rate = probed_rate
                if sample_count is None:
                    sample_count = probed_count
        else:
            data_format = "wav"
            rate = spec.rate if spec.rate is not None else 44100
            sample_count = spec.sample_count if spec.sample_count is not None else 0
            data = _wav_silent(rate)
        if rate is None:
            rate = 44100
        if sample_count is None:
            sample_count = 0
        _asset_id, md5ext = self._store(data, data_format)
        return data_format, _asset_id, md5ext, rate, sample_count


# ---------------------------------------------------------------------------
# Structural validation
# ---------------------------------------------------------------------------


def _validate_input_value(
    value: Any,
    owner: str,
    blocks: dict[str, Any],
    variable_ids: set[str],
    list_ids: set[str],
    broadcast_ids: set[str],
) -> None:
    if not isinstance(value, list) or not value:
        raise RuntimeError(
            f"internal compiler error: malformed input on block {owner}"
        )
    code = value[0]
    if code not in (1, 2, 3):
        raise RuntimeError(
            f"internal compiler error: bad input mode {code!r} on block {owner}"
        )
    for item in value[1:]:
        if isinstance(item, str):
            if item not in blocks:
                raise RuntimeError(
                    f"internal compiler error: block {owner} references "
                    f"missing block {item}"
                )
        elif isinstance(item, list) and item:
            primitive = item[0]
            if primitive not in range(4, 14):
                raise RuntimeError(
                    f"internal compiler error: bad primitive {primitive!r} "
                    f"on block {owner}"
                )
            if primitive == 12 and (len(item) < 3 or item[2] not in variable_ids):
                raise RuntimeError(
                    f"internal compiler error: inline variable on block {owner} "
                    "does not exist"
                )
            if primitive == 13 and (len(item) < 3 or item[2] not in list_ids):
                raise RuntimeError(
                    f"internal compiler error: inline list on block {owner} "
                    "does not exist"
                )
            if primitive == 11 and (len(item) < 3 or item[2] not in broadcast_ids):
                raise RuntimeError(
                    f"internal compiler error: inline broadcast on block {owner} "
                    "does not exist"
                )
        else:
            raise RuntimeError(
                f"internal compiler error: bad input item on block {owner}"
            )


def validate_project(project: dict[str, Any]) -> None:
    targets = project.get("targets")
    if not isinstance(targets, list) or not targets:
        raise RuntimeError("internal compiler error: project has no targets")
    stage = targets[0]
    if not stage.get("isStage"):
        raise RuntimeError("internal compiler error: stage is not first")
    stage_variables = {vid for vid in stage.get("variables", {})}
    stage_lists = {lid for lid in stage.get("lists", {})}
    broadcast_ids = set(stage.get("broadcasts", {}))
    for target in targets:
        target_name = target.get("name")
        variables = set(target.get("variables", {}))
        lists = set(target.get("lists", {}))
        all_variables = variables | stage_variables
        all_lists = lists | stage_lists
        blocks = target.get("blocks", {})
        for block_id, block in blocks.items():
            if not isinstance(block, dict):
                raise RuntimeError(
                    f"internal compiler error: primitive {block_id} left at "
                    f"top level of target {target_name}"
                )
            opcode = block.get("opcode")
            if not isinstance(opcode, str):
                raise RuntimeError(
                    f"internal compiler error: block {block_id} has no opcode"
                )
            if block.get("topLevel"):
                if not isinstance(block.get("x"), (int, float)) or not isinstance(
                    block.get("y"), (int, float)
                ):
                    raise RuntimeError(
                        f"internal compiler error: top-level block {block_id} "
                        "has no editor position"
                    )
            for key in ("next", "parent"):
                ref = block.get(key)
                if ref is not None and ref not in blocks:
                    raise RuntimeError(
                        f"internal compiler error: block {block_id} {key} "
                        f"references missing block {ref}"
                    )
            for input_name, value in block.get("inputs", {}).items():
                _validate_input_value(
                    value,
                    block_id,
                    blocks,
                    all_variables,
                    all_lists,
                    broadcast_ids,
                )
            for field_name, field_value in block.get("fields", {}).items():
                if not isinstance(field_value, list) or len(field_value) != 2:
                    raise RuntimeError(
                        f"internal compiler error: bad field {field_name} on "
                        f"block {block_id}"
                    )
                if field_name == "VARIABLE":
                    if field_value[1] not in all_variables:
                        raise RuntimeError(
                            f"internal compiler error: block {block_id} uses "
                            f"missing variable id {field_value[1]!r}"
                        )
                elif field_name == "LIST":
                    if field_value[1] not in all_lists:
                        raise RuntimeError(
                            f"internal compiler error: block {block_id} uses "
                            f"missing list id {field_value[1]!r}"
                        )
                elif field_name == "BROADCAST_OPTION":
                    if field_value[1] not in broadcast_ids:
                        raise RuntimeError(
                            f"internal compiler error: block {block_id} uses "
                            f"missing broadcast id {field_value[1]!r}"
                        )
        definitions = {
            block.get("mutation", {}).get("proccode"): block_id
            for block_id, block in blocks.items()
            if isinstance(block, dict)
            and block.get("opcode") == "procedures_prototype"
        }
        for block_id, block in blocks.items():
            if not isinstance(block, dict):
                continue
            if block.get("opcode") == "procedures_definition":
                custom = block.get("inputs", {}).get("custom_block")
                if not (
                    isinstance(custom, list)
                    and len(custom) == 2
                    and isinstance(custom[1], str)
                    and custom[1] in blocks
                ):
                    raise RuntimeError(
                        f"internal compiler error: procedure definition "
                        f"{block_id} has no prototype"
                    )
                prototype = blocks[custom[1]]
                if prototype.get("opcode") != "procedures_prototype":
                    raise RuntimeError(
                        f"internal compiler error: definition {block_id} "
                        "points at a non-prototype"
                    )
            if block.get("opcode") == "procedures_call":
                proccode = block.get("mutation", {}).get("proccode")
                if proccode not in definitions:
                    raise RuntimeError(
                        f"internal compiler error: call {block_id} targets "
                        f"missing procedure {proccode!r}"
                    )
    for index, target in enumerate(targets):
        expected_stage = index == 0
        if bool(target.get("isStage")) != expected_stage:
            raise RuntimeError(
                "internal compiler error: only the first target may be the stage"
            )
        if expected_stage and target.get("layerOrder") != 0:
            raise RuntimeError("internal compiler error: stage layerOrder must be 0")


def _check_assets(project: dict[str, Any], assets: dict[str, bytes]) -> None:
    for target in project["targets"]:
        for costume in target["costumes"]:
            if costume["md5ext"] not in assets:
                raise RuntimeError(
                    f"internal compiler error: missing asset "
                    f"{costume['md5ext']} for costume {costume['name']}"
                )
        for sound in target["sounds"]:
            if sound["md5ext"] not in assets:
                raise RuntimeError(
                    f"internal compiler error: missing asset "
                    f"{sound['md5ext']} for sound {sound['name']}"
                )


# ---------------------------------------------------------------------------
# Output and public API
# ---------------------------------------------------------------------------


def _zip_write(zip_file: zipfile.ZipFile, name: str, data: bytes) -> None:
    info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
    info.compress_type = zipfile.ZIP_DEFLATED
    info.external_attr = 0o644 << 16
    zip_file.writestr(info, data)


def write_sb3(project: dict[str, Any], assets: dict[str, bytes], out_path: str) -> None:
    out_path = os.fspath(out_path)
    parent = os.path.dirname(os.path.abspath(out_path))
    if parent:
        os.makedirs(parent, exist_ok=True)
    project_bytes = json.dumps(project, ensure_ascii=False, indent=2).encode("utf-8")
    with zipfile.ZipFile(out_path, "w", zipfile.ZIP_DEFLATED) as archive:
        _zip_write(archive, "project.json", project_bytes)
        for name in sorted(assets):
            _zip_write(archive, name, assets[name])


def compile_source(
    source: str,
    out_sb3: Optional[str] = None,
    *,
    assets_dir: Optional[str] = None,
    path: Optional[str] = None,
    optimize: int = 3,
) -> dict[str, Any]:
    """Compile Lua *source* and optionally write an ``.sb3`` file."""

    source = source.lstrip("\ufeff")
    block = parse_lua(source, path)
    project_table, env = read_project_table(block, path)
    project_table = resolve_project_modules(project_table, path)
    spec = parse_project_spec(project_table, env, path)
    compiler = Compiler(
        spec,
        env,
        path=path,
        optimize=optimize,
        assets_dir=assets_dir,
    )
    result = compiler.compile_project()
    project_json = result["project"]
    assets: dict[str, bytes] = result["assets"]
    _check_assets(project_json, assets)
    block_count = sum(len(target["blocks"]) for target in project_json["targets"])
    stats = {
        "targets": len(project_json["targets"]),
        "blocks": block_count,
        "assets": len(assets),
        "variables": sum(len(target["variables"]) for target in project_json["targets"]),
        "lists": sum(len(target["lists"]) for target in project_json["targets"]),
        "scripts": sum(
            len(target_spec.scripts)
            for target_spec in [spec.stage] + spec.sprites
        ),
        "procedures": sum(
            len(target_spec.procedures)
            for target_spec in [spec.stage] + spec.sprites
        ),
        "optimize": max(0, min(3, optimize)),
    }
    output = {
        "project": project_json,
        "assets": assets,
        "warnings": result["warnings"],
        "stats": stats,
        "path": path,
        "out": None,
        "source": spec,
    }
    if out_sb3 is not None:
        write_sb3(project_json, assets, out_sb3)
        output["out"] = os.fspath(out_sb3)
    return output


def compile_file(
    lua_path: str,
    out_sb3: str,
    *,
    assets_dir: Optional[str] = None,
    optimize: int = 3,
) -> dict[str, Any]:
    """Compile *lua_path* into *out_sb3* and return a summary dictionary."""

    lua_path = os.fspath(lua_path)
    try:
        with open(lua_path, "r", encoding="utf-8-sig") as handle:
            source = handle.read()
    except OSError as error:
        raise CompileError(f"cannot read input: {error}") from error
    result = compile_source(
        source,
        out_sb3,
        assets_dir=assets_dir,
        path=lua_path,
        optimize=optimize,
    )
    return result



def _compile_expr(expr: Expr, parent: Optional[str], ctx: Context) -> Ref:
    """Module-level bridge used by the input-encoding helpers."""
    if ctx.compiler is None:
        raise RuntimeError("internal compiler error: context has no compiler")
    return ctx.compiler._compile_expr(expr, parent, ctx)


def _build_cli() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="python -m s2l.lua_to_sb3",
        description="Compile a Lua project specification into a Scratch 3 .sb3 file.",
    )
    parser.add_argument("input", help="input .lua project file")
    parser.add_argument("-o", "--output", required=True, help="output .sb3 file")
    parser.add_argument(
        "--assets",
        default=None,
        metavar="DIR",
        help="directory containing the project's asset files",
    )
    parser.add_argument(
        "-O",
        "--opt",
        dest="optimize",
        type=int,
        choices=(0, 1, 2, 3),
        default=3,
        help="optimisation level (default: 3)",
    )
    parser.add_argument(
        "--stats",
        action="store_true",
        help="print compilation statistics as JSON",
    )
    parser.add_argument(
        "--explain",
        action="store_true",
        help="print compiler warnings and per-project decisions",
    )
    return parser


def main(argv: Optional[list[str]] = None) -> int:
    parser = _build_cli()
    args = parser.parse_args(argv)
    try:
        result = compile_file(
            args.input,
            args.output,
            assets_dir=args.assets,
            optimize=args.optimize,
        )
    except CompileError as error:
        print(str(error), file=sys.stderr)
        return 1
    except RuntimeError as error:
        print(str(error), file=sys.stderr)
        return 1
    if args.stats:
        print(json.dumps(result["stats"], indent=2, sort_keys=True))
    if args.explain:
        for warning in result["warnings"]:
            print(warning, file=sys.stderr)
    print(os.fspath(args.output))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
