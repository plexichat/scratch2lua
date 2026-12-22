# C port plan

The product is a C project. The Python `s2l/` package was the temporary oracle;
it is deleted at `9aaa4a5`, and no `.py` file ships in the tree. The committed
golden outputs and the scratch-vm differential are the parity record.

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
   `src/decompile` writes a `project.lua` byte-identical to the committed golden
   output at the same `-O` level. Assets and `main.lua` are compared too.
2. **Decompiler behaviour**: the C-generated Lua runs 30 frames under stock Lua
   5.4 and matches the scratch-vm trace within the harness tolerances.
3. **Compiler equivalent**: `src/compile` produces a `.sb3` that loads in
   scratch-vm and matches the committed expected trace for
   `native_counter`, `native_walk`, the compiler fixtures, and the decompiled
   2048 project. `project.json` is compared structurally (block IDs may differ;
   opcodes, inputs, fields and order must match).
4. **No Python**: `s2l/`, `tests/*.py` drivers and any remaining `.py` are
   deleted; the build and test commands are C/Lua only.

## Status

| Piece | State |
|---|---|
| C Lua engine (`c/src`) | committed at `7b16c99`; 50/50 conformance, real stdlib runs |
| Embeddable host API | `docs/HOST_API.md`; S1 implementing `c/src/slc_api.h` |
| C CLI skeleton | pending engine API |
| zip/JSON common | S3 porting |
| sb3 -> Lua | S3 porting, byte-identical gate |
| Lua -> sb3 | S4 porting, equivalence gate |
| Python oracle removal | done at `9aaa4a5`; 74 oracle-matched goldens plus 18 recorded from C for the 9 newer fixtures; golden 92/92, differential 44/44 |

## Non-negotiables

- Decompiled Lua stays native: no `vm.run`, opcode table, block-name dispatch,
  or `exec{op=...}`. The C emitter follows the same rules.
- The reverse compiler accepts ordinary Lua; unsupported constructs are hard
  errors, never silent meaning changes.
- `slc` is the differential oracle and is never embedded in emitted Lua.
