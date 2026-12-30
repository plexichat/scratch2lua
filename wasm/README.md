# wasm — the C engine in the browser

The rewrite engine (`c/src`) compiled to WebAssembly, plus the JS API the
browser host (`web/`) drives. It is the same C code the native host links: no
engine semantics live here, only the platform pieces wasm needs.

```
c/src/*.c  ──zig cc --target wasm32-wasi──▶  wasm/s2l_engine.wasm
                                                 │
                                wasm/wasi.mjs ───┤ in-memory filesystem
                                wasm/s2l_wasm.mjs┤ engine + JSPI fiber scheduler
                                wasm/index.js ───┘ player-facing factory
```

## Layout

| File | Purpose |
|---|---|
| `s2l_engine.wasm` | The engine: `s2lw_open/step/snapshot/input/close` over `c/src/host_engine.h`. |
| `build.mjs` | Rebuilds the module with `zig cc` (wasm32-wasi). |
| `wasm_api.c` | Thin C surface exported to JS; forwards to `s2l_engine_*`. |
| `setjmp_rt.c` | wasi-libc's missing `__wasm_setjmp`/`__wasm_longjmp` hooks (LLVM's `-wasm-enable-sjlj` lowering), weak so newer libc versions win. |
| `setjmp_tag.c` | The `__c_longjmp` exception tag LLVM 22 expects the runtime to define. |
| `wasi.mjs` | WASI preview1 host backed by an in-memory filesystem. |
| `s2l_wasm.mjs` | Engine loader, project handle (`step`, `stepRaw`, `run`), fiber scheduler. |
| `index.js` | `createEngine({ files, fps, seed })` — the shape `web/js/engine.js` detects. |
| `node.mjs` | Node helpers: read a decompiled project directory into a file map. |
| `native_trace.c` | Native driver that writes the same per-frame JSON (parity only). |
| `smoke.mjs` | Runs a project (or `--fixture FILE`) on both engines and compares frames byte for byte; `--wasm PATH` selects the engine module. |

## Requirements

- Node 24 with `--experimental-wasm-jspi`, or a browser with JSPI enabled.
  The engine's coroutines are stackful, so the runtime switches WebAssembly
  stacks; without JSPI `loadEngine()` throws with that message.
- `zig` (0.15.2 pinned in CI; 0.17.1 also tested) to rebuild the module.
  Consumers only need the checked-in `s2l_engine.wasm`.

## Build

```sh
node wasm/build.mjs                 # writes wasm/s2l_engine.wasm (lua54 backend)
node wasm/build.mjs --backend slc   # custom C interpreter instead
node wasm/build.mjs --opt 0 --out build/wasm/debug.wasm
```

The default backend is `lua54` (vendored stock Lua 5.4); `--backend slc`
selects the custom C interpreter. LuaJIT has no wasm32 target and is rejected.

The compile line is `-target wasm32-wasi -mcpu=baseline+exception_handling
-fwasm-exceptions -mllvm -wasm-enable-sjlj`, because the VM uses
`setjmp`/`longjmp` for its error unwinding and wasm needs the exception-handling
lowering for that. `setjmp_rt.c` supplies the runtime hooks older wasi-libc does
not ship, and `setjmp_tag.c` defines the exception tag LLVM 22 makes external.
The Lua VM is built with `-DLUA_USE_JUMPTABLE=0`: the switch dispatch lowers to
a wasm `br_table` and runs ~13% faster than the computed-goto dispatch.

Keep the default `--opt 2`: `--opt 3` produces the same size and the same
speed within noise, and `-mcpu=...+bulk_memory` is a wash. Do not use `-flto`:
plain LTO fails to link the SJLJ lowering, and the mixed-LTO workaround breaks
`os.date("*t")` on 2048 (`date result cannot be represented in this
installation`).

## Use (headless, Node)

```js
import { loadEngine } from './wasm/s2l_wasm.mjs';
import { readProjectDir } from './wasm/node.mjs';

const engine = await loadEngine();                 // Node: --experimental-wasm-jspi
const files = await readProjectDir('out/game2048'); // decompiled project dir
const project = await engine.openProject(files, { fps: 30, seed: 0 });

for (let i = 0; i < 60; i++) {
  const frame = await project.step();
  console.log(frame.frame, frame.targets.map((t) => t.name).join(','));
}
project.close();
```

`project.step(input)` returns the host frame payload (SPEC 4.1 plus the host
fields): `targets` (x/y/direction/size/visible/costume/effects/say/vars/lists),
`pen`, `sounds`, `threads`, `timer`, `mouse`, `answer`, `clones`. `stepRaw()`
returns the same JSON as text, `run(n)` collects frames, and `liveThreads` holds
the last step's thread count.

Input is per frame: `{ keysDown: 'left arrow\nspace', click, mouseDown, mouseX,
mouseY, answer, username }`.

Files are a `Map<path, Uint8Array>` of project-relative paths (`project.lua`,
`assets/…`, `stdlib/scratch.lua`). If a project has no `stdlib/`, `node.mjs`
merges the repository's copy in.

## Use (browser host)

`web/js/engine.js` looks for `wasm/index.js` and calls its factory with the
project files; the player then calls `step(input)` once per animation frame.
JSPI makes a single step asynchronous, so the controller keeps one advance in
flight and returns the most recently completed frame; `stepAsync(input)` awaits
a fresh frame.

```js
import { createEngine } from './wasm/index.js';
const player = await createEngine({ files, fps: 30, seed: 0 });
player.step(input);          // frame from the previous advance, or null
const frame = await player.stepAsync(input);
player.close();
```

The player passes `traceLists: false` and `leanSnapshot: true`: the lua54
backend then skips variables, lists, sounds and threads in `fill_frame` and the
snapshot JSON, which is what the browser renderer does not read. Mast 3D's
per-frame snapshot drops from 2.66 MB to 156 KB, physics from 48 KB to 23 KB,
and 2048 from 4.0 KB to 2.8 KB. The default (`leanSnapshot: false`,
`traceLists: true`) is unchanged for trace parity and the native host.
`tracePen`, `fencing` and `miscLimits` must stay on: `tracePen: false` maps to
pen mode `count` and drops the pen geometry, and the other two change Scratch
semantics.

## Parity

```sh
node --experimental-wasm-jspi wasm/smoke.mjs                              # examples/native_counter.lua
node --experimental-wasm-jspi wasm/smoke.mjs --fixture examples/wasm_numbers.lua
node --experimental-wasm-jspi wasm/smoke.mjs --wasm build/wasm/s2l_engine.wasm
node --experimental-wasm-jspi wasm/smoke.mjs --project DIR                # a decompiled project
```

`smoke.mjs` compiles `native_trace.c` against `c/src` with the host compiler,
runs the same frames through both engines and compares the snapshot lines
byte for byte: targets, effects, say bubbles, variables, lists, pen ops, sounds
and every thread's state and source `line`. `--fixture` stages any Lua project
file with the repository stdlib the same way as the default example, and
`--wasm` loads a specific engine module instead of the committed
`wasm/s2l_engine.wasm`. `examples/wasm_numbers.lua` is the numeric-edge
fixture for the snapshot number formatter: negatives, large integers beyond
2^53 and 2^64, exponent boundaries (`1e-6`/`1e-7`, `1e20`/`1e21`), shortest
round-trip fractions, subnormals, NaN/Inf and `-0` in both numeric variables
and list items.

CI rebuilds the module with Zig 0.15.2 into `build/wasm/s2l_engine.wasm` and
runs the smoke test on the committed module, the fresh module and the numeric
fixture. The two modules are not byte-identical across host platforms because
Zig embeds its libc source paths (the committed module was built on Windows,
CI on Linux), so the job verifies both behaviorally instead of comparing
bytes.

Measured on this machine: the committed example (60 frames) and 36 freshly
decompiled fixtures (30 frames each, including the multi-script `control_loops`,
`clones_basic`, `clones_of_other`, `control_stop_*` and `custom_block_*`) are
byte-identical, and `game2048` matches for 120 frames. The only fixtures that
differ are `sensing_current` and `sensing_days_since_2000`, which read the wall
clock — the native engine is not reproducible against itself across those
either, so they are compared by eye rather than byte.

The lua54 sound callback resolves the playing target on the main state and
matches the running coroutine by its `lua_State` pointer, so sound events carry
the same `target` index as the custom VM; `game2048` (60 frames) and `physics`
(30 frames) are byte-identical again. Snapshot numbers are formatted with a
shortest-round-trip search that checks 16 digits first and binary-searches the
precision otherwise, producing the same bytes as the old 1..17 loop.

### Suspension is exact

V8's JSPI gives a new WebAssembly stack the same linear-memory region as a
suspended one when the suspension is not in tail position, so a suspended
coroutine's C frames would be overwritten by the next coroutine to run. The
engine closes that hole itself: `lua_switch` copies the live part of the stack
out of the way before suspending and copies it back on resume
(`wasm_stack_copy_out` / `wasm_stack_copy_in` in `c/src/state.c`, wasm only).
A thread resumes into frames byte-identical to the ones it left, which is why
per-thread `line` and every other field now match on multi-script projects.

## Performance

A coroutine charges no fiber memory on wasm (`FIBER_GC_BYTES` is charged on the
native backends, where the engine allocates the stack). The host runtime owns
the wasm stack, and the only memory a wasm coroutine holds outside the GC heap
is its saved-stack copy, which is charged when it is written. Per-thread stack
accounting is not a rounding error here: while it charged a full 8 MB per
thread, Mast 3D inflated its GC threshold by 16 MB per live thread, grew the
heap to 445 MB and thrash-paged its load frame to 52-56 s. It is 64 KB per
thread now, which still adds up on clone-heavy projects.

Mast 3D on this machine, `wasm/s2l_engine.wasm` with the lean snapshot, five
frames after the load frame: step ~31-49 ms CPU, snapshot build ~14-17 ms,
156 KB of JSON, 134 MB of linear memory. The load frame is 4-8 s. Both are the
project's own work rather than suspension: a switch costs 2.4 us and Mast 3D
takes 37 of them per frame, about 0.1 ms of a 50 ms step.

In the browser player (headless Chromium, SwiftShader, medians), before ->
after the lean snapshot and renderer work: 2048 stepFrame 1.05 -> 0.70 ms
(rAF 28.0 -> 29.4 fps), physics 94.9 -> 63.7 ms (rAF 9.3 -> 14.1 fps), Mast 3D
77.5 -> 51.7 ms (rAF 0 -> 13.1 fps; the rAF loop no longer stalls on the load
frame's stale timestamp). Mast 3D's canvas rasterisation drops from 68 ms to
42 ms per frame and its renderer call from 4.5 ms to 0.8 ms.

That step is where the remaining time goes, and a profile of it (per-function
instruction counts, native driver, same project) says it is the runtime layer
rather than the project: of 3.3 M bytecode instructions per steady frame, 93%
run inside `stdlib/scratch.lua` — the `scratch.*` helpers the emitted code calls
for coercion, variable writes, list access and method dispatch — and 5% is the
project's own Lua. `scratch.num`, the method wrapper, `set_var`, `set_target_xy`
and the per-frame target snapshot are the five hottest of them.

Correctness of the accounting change is the byte parity above: the 60-frame
smoke example, the decompiled fixtures and `game2048` (60 frames) match the
native engine, and `mast3d` differs only in the variable that reads the wall
clock.
