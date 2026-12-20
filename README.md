# scratch2lua

A bidirectional compiler between Scratch 3 projects (`.sb3`) and native Lua 5.4.

`decompile` turns a Scratch project into ordinary Lua: real `if`/`for`/`while`,
real tables for variables and lists, real functions for custom blocks, and a
small `scratch` runtime for the parts where Scratch semantics differ. `compile`
turns ordinary Lua back into a `.sb3` that loads and runs in Scratch. The same
project can be run headlessly under Lua for differential testing against
`scratch-vm`.

## Requirements

- Python 3.10+ (standard library only)
- Lua 5.4 for running generated projects (`lua5.4`, `lua`, or `--lua PATH`)
- Optional: Node 18+ and `scratch-vm@5.0.300` for the reference differential
  harness and `roundtrip`

The C interpreter (`slc`) is built separately with `make -C c` and is described
under [C interpreter](#c-interpreter).

## Quick start

```bash
python -m s2l info
python -m s2l decompile project.sb3 -o out
cd out && lua main.lua          # interactive/headless runtime
```

Compile Lua back to Scratch:

```bash
python -m s2l compile examples/native_counter.lua -o counter.sb3
```

Run a project without writing a directory:

```bash
python -m s2l run project.sb3 --frames 30 --trace
```

Round-trip a project and compare the Lua and scratch-vm traces:

```bash
python -m s2l roundtrip project.sb3 -o work --frames 30 --seed 1
```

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

Generated projects copy `stdlib/` next to `main.lua`:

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

The decompiler accepts `-O0` through `-O3` (default `-O3`). The reverse compiler
accepts the same levels and can print statistics:

```bash
python -m s2l.lua_to_sb3 project.lua -o project.sb3 --stats --explain
```

O3 includes constant folding, dead-code elimination, redundant-yield removal
within straight-line blocks, and loop-invariant hoisting where it is safe.

## C interpreter

`c/` contains a standalone Lua 5.4-compatible interpreter and the `slc` host.
Build it with:

```bash
make -C c
```

`slc` runs `.lua` files directly and, with the Python toolchain available, can
run an `.sb3` by decompiling it to a temporary directory first:

```bash
bin/slc run project.sb3 --frames 30 --trace
```

`slc` is a test oracle and a standalone runner; it is never embedded in emitted
Lua.

## Tests

```bash
python -m pytest tests -q
python tests/acceptance_real.py
```

`tests/fixtures/generated/` holds 35 deterministic `.sb3` fixtures.
`tests/harness/` runs them under `scratch-vm` and under the generated Lua and
compares traces. `tests/acceptance_real.py` runs the four real projects
(`blank`, `game2048`, `physics`, `mast3d`) from `$S2L_REAL_DIR`.

## Repository layout

```
s2l/                 decompiler, reverse compiler, CLI
stdlib/              Lua runtime and utility modules
c/                   C Lua interpreter and slc host
tests/               fixtures, harness, unit and acceptance tests
examples/            hand-written native Lua projects
docs/SPEC.md         language and runtime specification
legacy/decompile.py  retired Python-runtime decompiler (not part of the build)
```

## License

MIT
