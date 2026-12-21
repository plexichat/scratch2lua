# C port plan

The product is a C project. The Python `s2l/` package is a temporary oracle: it
stays only until each ported piece produces byte-identical Lua (decompiler) or
an equivalent `.sb3` (compiler), then that Python piece is deleted. No `.py`
file ships in the final tree.

## Targets

```
bin/s2l                 C CLI (decompile, compile, run, roundtrip, info)
c/bin/slc               C Lua 5.4 interpreter + host (existing)
c/libslc.a              embeddable engine library for the host thread
src/common/             zip reader/writer, JSON reader/writer, assets
src/decompile/          .sb3 -> native Lua
src/compile/            native Lua -> .sb3
src/main.c              CLI and command dispatch
```

`src/` links `c/src` and runs generated projects with the embedded engine. It
never invokes Python.

## Verification gates

1. **Decompiler byte-identical**: for every fixture in
   `tests/fixtures/manifest.json` and for blank/game2048/physics/mast3d,
   `src/decompile` writes a `project.lua` byte-identical to the Python oracle at
   the same `-O` level. Assets and `main.lua` are compared too.
2. **Decompiler behaviour**: the C-generated Lua runs 30 frames under stock Lua
   5.4 and matches the scratch-vm trace within the harness tolerances.
3. **Compiler equivalent**: `src/compile` produces a `.sb3` that loads in
   scratch-vm and matches the Python-compiled project's trace for
   `native_counter`, `native_walk`, the compiler fixtures, and the decompiled
   2048 project. `project.json` is compared structurally (block IDs may differ;
   opcodes, inputs, fields and order must match).
4. **No Python**: after all gates pass, delete `s2l/`, `tests/*.py` drivers and
   any remaining `.py`; the build and test commands are C/Lua only.

## Status

| Piece | State |
|---|---|
| C Lua engine (`c/src`) | committed at `7b16c99`; 50/50 conformance, real stdlib runs |
| Embeddable host API | `docs/HOST_API.md`; S1 implementing `c/src/slc_api.h` |
| C CLI skeleton | pending engine API |
| zip/JSON common | S3 porting |
| sb3 -> Lua | S3 porting, byte-identical gate |
| Lua -> sb3 | S4 porting, equivalence gate |
| Python oracle removal | after gates 1-3 |

## Non-negotiables

- Decompiled Lua stays native: no `vm.run`, opcode table, block-name dispatch,
  or `exec{op=...}`. The C emitter follows the same rules as the Python one.
- The reverse compiler accepts ordinary Lua; unsupported constructs are hard
  errors, never silent meaning changes.
- `slc` is the differential oracle and is never embedded in emitted Lua.
