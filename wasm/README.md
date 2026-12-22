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
| `setjmp_rt.c` | wasi-libc's missing `__wasm_setjmp`/`__wasm_longjmp` hooks (LLVM's `-wasm-enable-sjlj` lowering). |
| `wasi.mjs` | WASI preview1 host backed by an in-memory filesystem. |
| `s2l_wasm.mjs` | Engine loader, project handle (`step`, `stepRaw`, `run`), fiber scheduler. |
| `index.js` | `createEngine({ files, fps, seed })` — the shape `web/js/engine.js` detects. |
| `node.mjs` | Node helpers: read a decompiled project directory into a file map. |
| `native_trace.c` | Native driver that writes the same per-frame JSON (parity only). |
| `smoke.mjs` | Runs a project on both engines and compares frames byte for byte. |

## Requirements

- Node 24 with `--experimental-wasm-jspi`, or a browser with JSPI enabled.
  The engine's coroutines are stackful, so the runtime switches WebAssembly
  stacks; without JSPI `loadEngine()` throws with that message.
- `zig` (0.15 tested) to rebuild the module. Consumers only need the checked-in
  `s2l_engine.wasm`.

## Build

```sh
node wasm/build.mjs                 # writes wasm/s2l_engine.wasm
node wasm/build.mjs --opt 0 --out build/wasm/debug.wasm
```

The compile line is `-target wasm32-wasi -mcpu=baseline+exception_handling
-fwasm-exceptions -mllvm -wasm-enable-sjlj`, because the VM uses
`setjmp`/`longjmp` for its error unwinding and wasm needs the exception-handling
lowering for that. `setjmp_rt.c` supplies the runtime hooks wasi-libc does not
ship.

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

## Parity

```sh
node --experimental-wasm-jspi wasm/smoke.mjs               # examples/native_counter.lua
node --experimental-wasm-jspi wasm/smoke.mjs --project DIR # a decompiled project
```

`smoke.mjs` compiles `native_trace.c` against `c/src` with the host compiler,
runs the same frames through both engines and compares the snapshot lines
byte for byte. On the committed example (60 frames) and on the decompiled
fixtures (`blank`, `motion_basics`, `custom_block_args`, `custom_block_warp`,
`clones_basic`, `clones_of_other`, `lists_basic`, `events_broadcast`, 30 frames
each) the traces are byte-identical.

**Known limitation.** V8's JSPI implementation hands a new WebAssembly stack the
same linear-memory region as a suspended one when the suspension happens in a
non-tail position, so a suspended coroutine's C stack can be overwritten while
another coroutine runs. Game state is unaffected — it lives in the heap, and the
frame snapshots above are identical — but the debugger's per-thread source
`line` can lag a frame (the line is recorded when a thread switches away, in
`c/src/state.c` under `__wasm__`). Projects with a single script match exactly.
Removing the limitation needs the VM's call frames on the heap (or a full
Asyncify build) rather than the C stack.
