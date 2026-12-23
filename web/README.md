# Browser host — the player page

A TurboWarp-style player for scratch2lua projects: pick a decompiled project
(a directory with `project.lua`, `main.lua`, `assets/` and `stdlib/`), run it
at the project's frame rate and watch the stage on a canvas.

```
web/
  index.html          the page (green flag, stop, open project, demo, stage)
  js/main.js          frame loop, UI wiring, page API (window.__player)
  js/project.js       project.lua metadata reader (same rules as host_project.c)
  js/renderer.js      canvas renderer (mirrors src/host/host_render.c)
  js/input.js         keyboard/mouse -> stage coordinates and key names
  js/engine.js        engine adapters: wasm runtime, trace replay, demo stub
  demo/               a small decompiled project used by the demo button and tests
  serve.mjs           static server (repo root, project directories, mounts)
  tools/verify.mjs    browser vs native pixel gate over a recorded trace
  tools/smoke.mjs     headless behaviour test (rendering, input, frame rate)
```

## Run

```sh
node web/serve.mjs --project 2048=~/.capy/work/play2048
# http://127.0.0.1:8123/web/index.html?project=/projects/2048/
```

`--project name=dir` serves a decompiled project directory under
`/projects/<name>/`; a directory without `manifest.json` gets a synthesised
file listing, so no project needs preparing. `--mount /prefix=dir` serves an
arbitrary directory the same way (the verification harness uses it for traces).

The page itself is plain ES modules with no build step. It can be served from
any static file server as long as the project directory exposes `manifest.json`
(a JSON array of relative paths, or `{ "files": [...] }`) or a listing at
`?listing=1`.

Opening a project from disk needs no server at all: use **Open project**
(`<input webkitdirectory>`) or drop a folder on the page.

URL parameters:

| parameter | meaning |
| --- | --- |
| `project` | project directory URL to load at startup |
| `trace` | replay a recorded frame trace instead of running the engine |
| `name` | display name override |
| `autoplay=0` | load but do not start the frame loop |
| `seed` | engine random seed |
| `wasm` | explicit URL of the wasm JS module to load |
| `blank=1` | draw an empty white stage (used by the harness before load) |

## Engine contract

`js/engine.js` normalises whatever it is given into one frame shape, so the
renderer and input layer do not care where the frames come from:

```js
{ frame, timer, mouseX, mouseY, mouseDown, answer, cloneCount,
  targets: [{ name, clone, x, y, direction, size, visible, costume,
              say, sayKind, ghost, brightness, saturation, hue, effectMask }],
  penOps: [{ op: 'clear'|'line'|'dot'|'stamp'|'text', ... }],
  penCumulative, sounds, threads }
```

Three adapters implement it:

- **wasm** — wraps the WebAssembly runtime in `wasm/`. It auto-detects
  `wasm/index.js` (or `?wasm=<url>`) and calls `createEngine({ files, fps,
  seed })` with the project's `Map<path, Uint8Array>`. The returned controller
  runs the real engine: `stepAsync(input)` awaits one frame (JSPI makes a step
  asynchronous, so the page keeps one advance in flight), `step(input)` returns
  the latest completed frame for the frame clock, `reset()` restarts and
  `close()` frees the engine. Input is translated to the runtime's shape —
  `keys` joined into `keysDown` with newlines, `click`/`mouseDown` as 0/1,
  stage-space `mouseX`/`mouseY` — and frames are normalised from the SPEC 4.1
  payload (the C API's field spelling, `pen_ops`, numeric `say_kind` and pen op
  codes, are accepted as well as trace field names). A failed step is rethrown
  rather than repeated: a crashed engine must not freeze the stage silently.
  The page needs `wasm/s2l_engine.wasm` served from the same origin, and a
  browser with WebAssembly JSPI. The player asks for a render-only snapshot
  (`traceLists: false`, `leanSnapshot: true`): it draws targets and pen ops
  only, so variables, lists, sounds and threads are left out of the per-frame
  JSON (Mast 3D drops from 2.66 MB to 156 KB per frame).
- **trace** — replays `docs/SPEC.md` 4.1 frame lines, including the host
  extensions (pen ops with `op`, `say_kind`, effects). This is what the pixel
  gates run through.
- **stub** — a scripted demo with a backdrop, a pen-trailing ball, a sprite
  that follows the mouse and a say bubble, used when no runtime is present so
  the page is always playable and the renderer is always exercised.

Input reaches the engine as
`{ keys, mouseX, mouseY, mouseDown, click }`: `keys` are held-key names in the
native host's spelling (`a`–`z`, `0`–`9`, `space`, `enter`, `shift`,
`left arrow`, `up arrow`, `right arrow`, `down arrow`), `mouseX`/`mouseY` are
stage coordinates clamped to the stage and rounded to three decimals, and
`click` is true for exactly the step after a press.

## Rendering

`js/renderer.js` draws the same layers in the same order as the native
software renderer: opaque white stage, backdrop, pen layer, sprites in frame
order, say/think bubbles. It reproduces the native placement rules (rotation
centre, size, direction, rotation style, ghost/brightness/colour/saturation),
the pen's odd-width half-unit snap with round caps and its premultiplied
composite, and the bubble layout (Segoe UI 14 px, 180 px wrap width, 8 px
padding, black border, say tail or think dots).

Pen ops are drawn in runs: consecutive opaque lines (or dots) with the same
colour, size and alpha share one path and one stroke/fill call, styles are
cached, and dots that fall outside the stage are skipped while dots that cover
the whole stage use a full-stage fill. Translucent ops stay separate so
overlapping segments composite as before. Batched paths rasterise with slightly
different anti-aliasing than the native per-segment strokes (physics MAE
0.53 -> 0.63, Mast 3D 0.32 -> 0.65, both far inside the gate limits) and cut
Mast 3D's canvas rasterisation from 61 ms to 41 ms per frame in SwiftShader.

The native renderer rasterises SVG costumes through nanosvg; the browser uses
the browser's own SVG rasteriser at the costume's natural size and samples
that bitmap, which keeps scaled sprites crisp instead of re-rasterising them
per draw. Two consequences, both measured below: linear/radial gradients and
`<text>` elements are laid out slightly differently from nanosvg (gradients
can differ by a few dozen levels across a large area), which is why the demo
backdrop uses flat fills.

## Verification

```sh
cmake -S src/host -B build/host -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build/host --target scratchhost s2l-verify

# live: the wasm engine in the page vs the native engine, both running the project
node web/tools/verify.mjs --project ~/.capy/work/play2048 --frames 60 \
  --out ~/.capy/work/scra30/live2048

# trace: the same recorded frames through the page and through scratchhost
node web/tools/verify.mjs --project ~/.capy/work/play2048 \
  --trace ~/.capy/work/ref/capture/game2048/trace.jsonl --frames 60 \
  --out ~/.capy/work/scra30/verify2048
```

`web/tools/wasm-frames.mjs` steps a project straight on the runtime
(`node --experimental-wasm-jspi web/tools/wasm-frames.mjs --project DIR`) and
prints the normalised frame fields, which is the quickest way to check a
runtime change against what the adapter expects.

`verify.mjs` serves the project, renders the same trace frames with
`scratchhost render --renderer cpu`, replays the same frames through the page
in headless Chromium, writes both frame sets as PNGs and runs `s2l-verify
compare` (the standard pixel gates: agreement `mae <= 12`, `pct_over_tol <=
0.10`, coverage agreement `<= 0.05`, plus the not-blank and per-region gates).
Without a built `s2l-verify` it falls back to a JavaScript implementation of
the same metrics. Trace slices are written next to the output and fetched by
the page rather than passed through the devtools pipe, so multi-megabyte Mast
3D frames work.

Measured against the native host (scale 1, `s2l-verify compare`, tolerance 32).
**Trace** runs replay a recorded trace through the page; **live** runs step the
WebAssembly engine in the page and the native engine in `scratchhost run
--live --no-window`, so the gate compares two live engines frame for frame.

| project | mode | frames | mean MAE | pct over tol | coverage delta |
| --- | --- | --- | --- | --- | --- |
| game2048 | live (wasm) | 60 | 0.0129 | 0.00003 | 0.0002 |
| game2048 | trace | 60 | 0.0005 – 0.0248 | ≤ 0.00005 | ≤ 0.0004 |
| physics (pen) | live (wasm) | 30 | 0.6334 | 0.00646 | 0.0035 |
| physics (pen) | trace | 60 | 0.4948 | 0.00424 | 0.0018 |
| demo (pen + say bubble) | live (wasm) | 30 | 1.1338 | 0.00590 | 0.0021 |
| demo (pen + say bubble) | trace | 40 | 1.1319 | 0.00589 | 0.0021 |
| mast3d (pen + stamps) | live (wasm) | 4 | 0.6480 | 0.01135 | 0.0001 |
| mast3d (pen + stamps) | trace | 20 | 0.3067 | 0.00030 | 0.0236 |

Live Mast 3D runs on the wasm engine (the earlier GC trap on suspended
threads is fixed); the live gate compares four frames because each frame is
the project's full 3D scene. The live physics and Mast 3D numbers include the
batched-pen anti-aliasing difference described above; 2048 has no pen ops and
is unchanged.

The harness never passes on a short run: a failed step, a stalled frame index
or fewer frames than requested all fail the check.

`web/tools/smoke.mjs` drives the page itself: it loads the demo, steps frames,
checks the canvas, moves a real mouse over the stage, holds and releases a key,
clicks once (asserting the click is consumed exactly once) and measures the
rAF frame loop (30.9 fps over 1 s at the time of writing).

```sh
node web/tools/smoke.mjs --out ~/.capy/work/scra30/smoke
```
