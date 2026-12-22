# scratch2lua

A bidirectional compiler between Scratch 3 projects (`.sb3`) and native Lua 5.4.

`decompile` turns a Scratch project into ordinary Lua: real `if`/`for`/`while`,
real tables for variables and lists, real functions for custom blocks, and a
small `scratch` runtime for the parts where Scratch semantics differ. `compile`
turns ordinary Lua back into a `.sb3` that loads and runs in Scratch. The same
project can be run headlessly under Lua for differential testing against
`scratch-vm`.

The shipped toolchain is C: the `s2l` host embeds a Lua 5.4-compatible engine
(`c/src`), the translators live in `src/lua/`, and the runtime host is in
`src/host/`. No Python is required to build or run it.

## Requirements

- A C11 compiler (gcc or clang) and `make`.
- Lua 5.4 for running generated projects (`lua5.4`, `lua`, or `--lua PATH`).
- Optional: Node 18+ and `scratch-vm@5.0.300` for the reference differential
  harness.

## Build

```bash
make s2l slc
```

On Windows with MinGW, `mingw32-make CC=gcc s2l slc` builds `bin/s2l.exe` and
`c/bin/slc.exe`.

## Quick start

```bash
bin/s2l version
bin/s2l sb3info project.sb3
bin/s2l decompile project.sb3 -o out
cd out && lua main.lua          # headless runtime
```

The C `s2l` host currently exposes `decompile`, `sb3info` and `version`.
`compile` and `run` are being wired into the same host; the standalone
`tests/c/compile_host` exercises the compiler today.

## Native output

Generated Lua is not a block VM. A Scratch script becomes a function that
receives `self`; variables and lists are tables; custom blocks are methods.

```lua
scratch.when_green_flag(function(self)
  self.vars.score = 0
  for _ = 1, 10 do
    self:move(10)
    self:bump(1)
    scratch.yield()
  end
  table.insert(self.lists.items, 4)
  self:say("done " .. self.vars.score)
end)
```

`self.vars.name` and `self.lists.name` are real tables. `self.x`, `self.y`,
`self.direction`, `self.size` and `self.visible` are properties. `self:move(10)`,
`self:say("hi")` and `self:jump(5)` are method calls. `scratch.stage` is the
stage object. Operators are native where Lua and Scratch agree; `scratch.add`,
`scratch.eq` and friends are used where Scratch's coercion differs.

## Timing model

The runtime is deterministic: every live thread is resumed at most once per
frame, and a loop iteration ends that thread's turn for the frame. This matches
Scratch for loops that change something visible and is the documented
approximation for pure-computation loops.

Warp procedures run without per-iteration yields until Scratch's 500 ms warp
budget is exhausted. `--vectorize` (off by default) additionally elides yields
in provably pure loops; it changes frame timing and is intended for batch
computation, not for trace comparison.

## Standard library

`s2l decompile` copies `stdlib/` next to `main.lua` in the output directory,
so the decompiled project runs as-is:

```bash
s2l decompile project.sb3 -o out/ && lua out/main.lua
```

Pass `--no-stdlib` to skip the copy when you vendor the runtime yourself. The
copied tree contains:

- `scratch.lua` — runtime, target object model, events, motion, looks, sound,
  sensing, operators, data, clones, pen, trace output.
- `scratch/oo.lua` — classes, inheritance and mixins for larger Lua programs.
- `scratch/pen.lua` — line, triangle, circle, polygon and bitmap-font text
  helpers.
- `scratch/font.lua` — compact 5x7 bitmap font.
- `scratch/assets.lua` — costume/sound asset probing (SVG, PNG, WAV).
- `scratch/vec.lua` — Vec2/Vec3/Mat4 maths for 3D projects.

All modules are plain Lua 5.4 and work with the stock interpreter.

## Optimisation

The decompiler accepts `-O0` through `-O3` (default `-O3`):

```bash
bin/s2l decompile project.sb3 -o out -O 3 --stats
```

O3 includes constant folding, dead-code elimination, redundant-yield removal
within straight-line blocks, and loop-invariant hoisting where it is safe.

## C interpreter

`c/` contains a standalone Lua 5.4-compatible interpreter and the `slc` host.
Build it with:

```bash
make -C c
```

`slc` runs `.lua` files directly and is the differential-test oracle. It is
never embedded in emitted Lua.

## Tests

The test drivers are Lua 5.4 plus the Node scratch-vm reference runner; see
[`tests/README.md`](tests/README.md).

```bash
make s2l slc compile-host
lua tests/fixtures/verify.lua
LUA=/path/to/lua5.4 lua tests/harness/differential.lua
LUA=/path/to/lua5.4 lua tests/stdlib/run.lua
LUA=/path/to/lua5.4 lua tests/lua_to_sb3/run.lua
LUA=/path/to/lua5.4 lua tests/c_decompiler/run.lua
LUA=/path/to/lua5.4 lua tests/acceptance_real.lua
```

`tests/fixtures/generated/` holds the committed 35-scenario corpus with
SHA-256 checksums. `tests/harness/` runs it under `scratch-vm` and under the
generated Lua and compares traces. `tests/acceptance_real.lua` runs the four
real projects (`blank`, `game2048`, `physics`, `mast3d`) from
`$S2L_REAL_DIR`.

## Repository layout

```
c/                   C Lua interpreter and slc host
src/                 s2l host, translators (src/lua), runtime host (src/host)
stdlib/              Lua runtime and utility modules
tests/               committed fixtures, Lua drivers, Node reference runner
examples/            hand-written native Lua projects
docs/SPEC.md         language and runtime specification
```

## License

MIT
