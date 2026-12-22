# C port plan

The product is a C project. The Python `s2l/` package was the temporary oracle;
it is deleted at `9aaa4a5`, and no `.py` file ships in the tree. The committed
golden outputs and the scratch-vm differential are the parity record.

## Targets

```
bin/s2l                 C CLI (decompile, compile, run, sb3info, version)
c/bin/slc               C Lua 5.4 interpreter + host
c/src/                  C Lua engine, slc host, host_engine API
src/main.c              CLI and command dispatch
src/cli_files.c/.h      CLI filesystem and workspace helpers
src/lua/s2l.lua         .sb3 -> canonical Lua translator
src/lua/compile.lua     native Lua -> .sb3 translator
src/lua/json.lua        JSON encoder used by the compiler
src/ast_export.c        C AST export for the Lua compiler
src/sb3_writer.c        deterministic .sb3 writer
src/common/             vendored miniz and cJSON
src/host/               runtime host (window, renderer, audio, debug UI, .exe packaging)
stdlib/                 Lua runtime and utility modules
tests/                  fixtures, harness, compiler fixtures, conformance
```

`src/` links `c/src` and runs generated projects with the embedded engine. It
never invokes Python.

## Verification gates

1. **Decompiler byte-identical**: for every fixture in
   `tests/fixtures/manifest.json` and for blank/game2048/physics/mast3d,
   `s2l decompile` (`src/lua/s2l.lua`) writes a `project.lua` byte-identical to
   the committed golden output at the same `-O` level. Assets and `main.lua` are
   compared too.
2. **Decompiler behaviour**: the C-generated Lua runs 30 frames under stock Lua
   5.4 and matches the scratch-vm trace within the harness tolerances.
3. **Compiler equivalent**: `s2l compile` (`src/lua/compile.lua`) produces a
   `.sb3` that loads in scratch-vm and matches the committed expected trace for
   `native_counter`, `native_walk`, the compiler fixtures, and the decompiled
   2048 project. `project.json` is compared structurally (block IDs may differ;
   opcodes, inputs, fields and order must match).
4. **No Python**: `s2l/`, `tests/*.py` drivers and any remaining `.py` are
   deleted; the build and test commands are C/Lua only.

## Status

| Piece | State |
|---|---|
| C Lua engine (`c/src`) | committed at `7b16c99`; 50/50 conformance, real stdlib runs |
| Embeddable host API | `docs/HOST_API.md`; `c/src/host_engine.h`, host in `src/host/` |
| C CLI (`bin/s2l`) | `decompile`, `compile`, `run`, `sb3info`, `version` in `src/main.c` |
| zip/JSON common | vendored miniz and cJSON in `src/common/` |
| sb3 -> Lua | `src/lua/s2l.lua` via `s2l decompile`; byte-identical gate |
| Lua -> sb3 | `src/lua/compile.lua` + `src/ast_export.c` + `src/sb3_writer.c` via `s2l compile` and `tests/c/compile_host` |
| Python oracle removal | done at `9aaa4a5`; 74 oracle-matched goldens plus 18 recorded from C for the 9 newer fixtures; golden 92/92, differential 44/44 |

## Non-negotiables

- Decompiled Lua stays native: no `vm.run`, opcode table, block-name dispatch,
  or `exec{op=...}`. The C emitter follows the same rules.
- The reverse compiler accepts ordinary Lua; unsupported constructs are hard
  errors, never silent meaning changes.
- `slc` is the differential oracle and is never embedded in emitted Lua.
