# ref-capture — reference frames from upstream scratch-vm

Produces the ground truth the C host renderer is checked against: one PNG per
frame, exactly as `scratch-render` drew it, plus a per-frame `trace.jsonl` in
the `docs/SPEC.md` 4.1 format extended with the host fields documented in
`src/host/host_engine.h`.

This is the only Node in the tree besides `tests/harness`, and it is a
development tool: nothing it does ships inside the C host.

## Requirements

- Node 20+ (tested on 24.12).
- `npm install` in this directory (playwright + pngjs), then
  `npx playwright install chromium --no-shell` once per machine.
- A browser bundle of scratch-vm: this tool loads the published UMD builds
  from a `node_modules` that already has `scratch-vm`, `scratch-render`,
  `scratch-storage` and `scratch-svg-renderer` (the V2 bitmap adapter for
  bitmap costumes with `bitmapResolution` != 1). It looks in `$REF_VM_ROOT`,
  then `~/.capy/work/ref/node_modules`, then `./node_modules`. No bundler
  step is needed: `page/index.html` loads the four UMD files and
  `page/ref-capture.js` as classic scripts. Note the storage UMD exposes its
  class as `ScratchStorage.ScratchStorage`, not as the global itself.

## Usage

```sh
node src/host/tools/ref-capture/capture.mjs \
    --project ~/.capy/work/ref/real/mast3d.sb3 \
    --frames 60 --out ~/.capy/work/ref/capture/mast3d --fps 30
```

```sh
node src/host/tools/ref-capture/verify.mjs --dir ~/.capy/work/ref/capture/mast3d
node src/host/tools/ref-capture/verify.mjs --dir ~/.capy/work/ref/capture/blank --expect blank
```

`capture.mjs` writes:

| Path | Contents |
|---|---|
| `frames/ref_NNNN.png` | one PNG per frame, the stage canvas as scratch-render drew it, 480x360 |
| `trace.jsonl` | one JSON object per frame (SPEC 4.1 + `pen`, `sounds`, `threads`) |
| `meta.json` | versions, canvas size, WebGL renderer string, launch flags, per-frame step times, pen/sound counts |

`--start-at F` runs frames `0..F-1` without writing them, so a later window of
a deterministic run can be captured without changing the state that leads to
it. `--auto-answer TEXT` answers `ask and wait` immediately; without it a
question blocks its thread exactly as it does in Scratch.

## Determinism

The page installs the same frame model as `tests/harness/run_sb3.js`, so
traces from the two tools are comparable frame by frame:

- `Date.now()` and `performance.now()` are a virtual clock; frame `N` begins at
  `N * 1000 / fps`. The simulation reads no wall clock.
- `Math.random()` is the SPEC 4 LCG (1664525 / 1013904223). Only
  Scratch-visible random operations draw from the shared stream; VM-internal
  `uid()` generation uses a second stream so it cannot desynchronise it.
- `setTimeout`/`clearTimeout` are a virtual queue in virtual milliseconds
  (`say for secs` bubble expiry and sound durations use it).
- `runtime._step()` runs exactly once per frame, and
  `runtime.sequencer.timer` allows exactly one pass over the thread list, which
  is the one-loop-iteration-per-frame model of the Lua stdlib. Every live
  thread advances once per frame; threads started mid-pass also get their
  first step in the same pass.
- Warp procedures ("run without screen refresh") run to completion within one
  frame, as they do in TurboWarp: with the frozen virtual clock the
  sequencer's own 500 ms warp budget is never exhausted, which is exactly what
  heavy real-world warp procedures need. `--warp-budget N` (default
  50000000) caps block executions per warp thread per frame; exceeding it
  aborts the capture with an error naming the target, script and opcode, so a
  warp loop that would spin forever against the frozen clock is reported
  instead of silently truncating.
- The unbound `is TurboWarp?` reporter returns `true` and `is compiled?`
  `false`, matching TurboWarp's runtime without its compiler
  (`src/host/tools/ref-capture/page/ref-capture.js` patches
  `argument_reporter_boolean`).
- `days since 2000` and `current ()` read a fixed virtual instant
  (`2020-01-01T00:00:00Z`) plus the frame's virtual time instead of the real
  clock, so calendar values and per-frame deltas (`dt`) are reproducible
  across runs and match the C host's model when it consumes them.
- `vm.greenFlag()` runs before frame 0; frame 0 is the first step after it.
- No audio device is opened and no audio is decoded: a recording `SoundBank`
  replaces playback, and `decodeSoundPlayer` hands back the project's own
  `rate`/`sampleCount` metadata, which scratch-vm copies onto the sound record —
  exactly the duration `play sound until done` waits on (docs/SPEC.md 4).
- `sound_setvolumeto`, `sound_changevolumeby`, `sound_seteffectto` and
  `sound_changeeffectby` drop their already-resolved promise, as in the harness,
  because SPEC 4 does not make them yielding blocks.

Two harness patches are deliberately *not* applied: the costume `w`/`h` bounds
approximation and the `switch backdrop to and wait` workaround. With a real
renderer, bounds and collision come from the actual skins, which is what the C
host has to reproduce; and none of the reference projects use
`looks_switchbackdroptoandwait`.

## Trace extensions

Beyond SPEC 4.1, every line has:

```json
{"pen":[{"op":"line","x1":-10,"y1":0,"x2":10,"y2":0,"color":16711680,"size":3},
        {"op":"dot","x":0,"y":0,"color":255,"size":1},
        {"op":"stamp","x":5,"y":-5,"target":2,"costume":3,"size":100,"direction":90},
        {"op":"clear"}],
 "sounds":[{"asset":"83a9787d4cb6f3b7632b4ddfebf74367.wav","volume":100,"loops":1,"target":0}],
 "threads":[{"target":"Sprite1","target_index":1,"script":"whenflagclicked","state":"running"}]}
```

- `pen` — operations applied during this frame, in call order, in stage
  coordinates (y up, origin at the stage centre), captured by wrapping
  `renderer.penLine` / `penPoint` / `penStamp` / `penClear`. `color` is
  `0xRRGGBB` recovered from the renderer's `color4f`, and `a` is the alpha in
  the same `color4f` (`1 - transparency/100`: 1 opaque, 0 fully transparent —
  scratch-render premultiplies RGB by it, so a transparent "fog" op paints
  nothing; the C side must blend with this alpha, not paint opaque). `size` is
  the pen diameter in stage units. A stamp carries the stamping sprite's
  position, costume number (1-based), size percentage and direction (stamps
  take no penAttributes, so they carry no `a`); `target` is its
  index in this frame's `targets`, or -1 if the target no longer exists after
  the step.
  `scratch-render`'s `PenSkin.drawLine` adds +0.5 to both endpoints when the
  diameter is 1 or 3 (Scratch 2 pixel alignment); the trace records the
  un-offset coordinates, so a rasteriser that wants identical pixels applies
  that offset itself.
- `sounds` — every `SoundBank.playSound` call, i.e. the call the `play sound`
  and `play sound until done` blocks make. `asset` is the sound's `md5ext`,
  `volume` the target volume at play time, `loops` is 1 (the core sound blocks
  never loop), `target` is the index in this frame's `targets` (resolved after
  the step, so a clone created in the same frame still resolves).
- `threads` — live entries of `vm.runtime.threads` except monitor threads.
  `script` is the hat: `whenflagclicked`, `whenbroadcastreceived:go`,
  `whenkeypressed:space`, `whenIstartasaclone`, `define:<proccode>`, or the
  raw opcode for anything else. `state` is `running` (running, yield or
  yield-tick — the thread resumes next frame), `waiting` (blocked on a
  promise, e.g. `wait`, `say for secs`, `play sound until done`) or `done`.
  `target` is the target name;
  `target_index` is the same index used by `pen` and `sounds`, which is what
  `src/host/host_engine.h` asks for.

`meta.json` records the stage canvas size (480x360), the WebGL
`VERSION`/`UNMASKED_RENDERER_WEBGL` strings, `devicePixelRatio`, the renderer's
clear colour (`stage.background`, white `#ffffff`), the exact Chromium launch
flags, scratch-vm/scratch-render versions, per-frame `_step()` times, and pen
and sound totals.

## Verification

`verify.mjs` decodes every PNG with pngjs and reports, per frame, unique colour
count, the modal colour (backdrop), coverage outside it, and luminance
variance. For `--expect content` any frame with fewer than 12 unique colours or
under 2% coverage is a failure; `--expect blank` requires at most 2 unique
colours. It also cross-checks `trace.jsonl` against `meta.json`: line count,
required SPEC 4.1 fields, pen/sound op totals and per-frame counts.

## Failure modes

- A null `renderer._gl` gives blank PNGs. `capture.mjs` refuses to run unless
  the renderer reports a live WebGL context and every snapshot is a 480x360
  PNG; `meta.json` carries the renderer string so the run can be audited
  (`SwiftShader` here).
- The headless shell that Playwright uses by default has no real WebGL
  compositor in some builds, so this tool launches the full Chromium with
  `channel: 'chromium'` and software GL (`--use-gl=angle --use-angle=swiftshader
  --enable-unsafe-swiftshader --disable-gpu-sandbox`).
- A project that asks a question blocks its thread until `--auto-answer`.
- Sound playback duration comes from the project's `rate`/`sampleCount`
  metadata (as `tests/harness/run_sb3.js` and the C engine compute it); no
  audio is decoded or played.
