# TurboWarp reference benchmark

TurboWarp is the performance reference for this project. It compiles Scratch
blocks to JavaScript, so it is a much harder target than scratch-vm and a much
more honest one. This directory packs a project into a standalone TurboWarp HTML
and times it in Chromium on the same machine as the C runtime, so the two
numbers are directly comparable.

Everything here is headless. Nothing opens a window.

## Install

```sh
cd bench/turbowarp
npm install
npx playwright install chromium
```

## Pack a project

```sh
node pack.js <project.sb3> <out.html>
```

`pack.js` uses `@turbowarp/packager` to produce a self-contained HTML with the
TurboWarp VM compiled in. It sets `fps = 30` and `scale = 1`, which is what the
C harness measures against.

The reference projects are in `~/.capy/work/ref/real/`:

```sh
node pack.js C:/Users/dboyn/.capy/work/ref/real/game2048.sb3 C:/Users/dboyn/.capy/work/tw-ref/game2048.html
node pack.js C:/Users/dboyn/.capy/work/ref/real/physics.sb3  C:/Users/dboyn/.capy/work/tw-ref/physics.html
node pack.js C:/Users/dboyn/.capy/work/ref/real/blank.sb3    C:/Users/dboyn/.capy/work/tw-ref/blank.html
```

`node` needs Windows paths (`C:/...`), not MSYS paths (`/c/...`).

## Run

```sh
node bench.js <packed.html> [options]

  --frames N       frames per window (default 120)
  --skip N         frames to discard before the steady window (default 180)
  --repeat R       fresh page loads per run; reports best and spread (default 3)
  --batch-blocks N blocks in the tight-loop probe (default 24)
  --batch-steps N  minimum steps per block (default 8)
  --no-batch       skip the tight-loop probe
  --curve          print the per-frame step and draw series
  --json           machine-readable output
```

A run loads the page `--repeat` times and measures `--skip + --frames` frames
each time, then loads once more for the batch probe. On this machine that is
about 70 s for game2048 and 60 s for physics or blank. The browser is closed in
a `finally`, so a failed run does not leave Chromium behind.

## What is measured

`bench.js` installs its instrumentation before any project code runs and hooks
the VM the moment the packager assigns `window.vm`, which happens before the
project is loaded and started. Frame 0 is always caught.

- **step** wraps `Runtime.prototype._step`. This is the VM frame.
- **draw** wraps `renderer.draw`.

Two things about that are easy to get wrong, and the old version of this
harness got both:

1. **`_step` calls `renderer.draw()` itself.** The draw is inside the step, so
   `step_ms` and `draw_ms` are not additive: `draw` is a subset of `step`. The
   like-for-like column against `bench engine` is `step - draw`, not `step`.
2. **`renderer.draw()` returns immediately when nothing changed**
   (`if (!this.dirty) return`). A tight loop of `draw()` calls measures one real
   draw and then a no-op. The batch probe forces `dirty` before each call.

### Two windows

A Scratch project is not stationary, so one median over the opening is not a
steady-state number.

- **opening** — frames `0 .. frames-1`. This is the window the original numbers
  used, kept so they can be checked.
- **steady** — frames `skip .. skip+frames-1`.

`--skip 180` is the default. It comes from the per-frame curves in
`results/curve-*.json`, measured with `--curve --no-batch --repeat 1`:

| project | 0-100 | 100-140 | 140+ |
|---|---|---|---|
| game2048 | 0.30-0.40 ms | **2.19 ms then 1.20 ms** | 0.55-0.60 ms |
| physics | 3.9 -> 0.8 ms (JIT warmup) | 0.81 ms | 0.73-0.90 ms |
| blank | 0.05 ms | 0.05 ms | 0.05 ms |

game2048's intro ends with a transition burst at frames 100-140 that costs
3-4x the steady state, and physics spends its first ~100 frames warming up the
JIT. 180 clears both with margin. Note that the *opening* 100 frames of 2048
are **cheaper** than the steady state, not more expensive: the burst is at the
end of the intro, not spread across it.

### The clock is 100 us

`performance.now()` in Chromium is clamped to 0.1 ms. A 0.1 ms draw is one
tick, so a median over ticks cannot tell 0.05 ms from 0.15 ms. The **batch
probe** times blocks of consecutive steps and draws in a tight loop, growing
the block until it is at least 2 ms, and divides. That gives sub-tick
resolution. It is reported separately because it runs without the frame loop's
pacing, so it measures hot-cache cost rather than a real frame:

- `step_hot_ms` — `_step` in a loop, draw skipped when clean
- `step_dirty_ms` — `_step` with `dirty` forced, so the draw always runs
- `draw_hot_ms` — `draw()` with `dirty` forced
- `step_excl_draw_ms` — `step_dirty_ms - draw_hot_ms`

The probe advances the project, so it runs after the live windows and reports
the target and thread counts it ended on.

### Checks

Every run prints a `checks` block. A reference that silently measures a blank
canvas is worse than no reference, so the harness asserts:

- `hidden` / `visibility` — the page must be visible, or `_step` skips the draw
- `draw_calls` vs `draw_real` — calls where `dirty` was set, i.e. real draws
- `pixels` — `gl.readPixels` on the last frame of the window: canvas size,
  distinct colours, and the share held by the most common colour
- `targets`, `threads`, `project_timer` at the start and end of the window
- `fps.target` vs `fps.achieved` — whether rAF is pacing the run

## Measured on denex

AMD Ryzen 5 5600X, NVIDIA GeForce RTX 2070 SUPER, Windows 11.
Chromium 161.0.8219.4 (Playwright `chromium-1260`), headless, launched with
`--use-angle=d3d11 --enable-gpu --ignore-gpu-blocklist`.

`webgl`: `ANGLE (NVIDIA, NVIDIA GeForce RTX 2070 SUPER (0x00001E84) Direct3D11
vs_5_0 ps_5_0, D3D11)`, WebGL 2.0. Not SwiftShader.

120 frames per window, skip 180, 3 repeats. Spread is `(max-min)/min` over the
repeats.

| project | opening step | opening draw | steady step | steady draw | spread | batch step-only | batch draw hot |
|---|---|---|---|---|---|---|---|
| game2048 | 0.3 | 0.1 | **0.6** | **0.2** | 0% / 0% | 0.103 | 0.034 |
| physics | 1.1 | 0.1 | **0.8** | **0.1** | 0% / 0% | 0.427 | 0.010 |
| blank | 0.0 | 0.0 | **0.0** | **0.0** | 0% / 0% | ~0 | 0.006 |

All in milliseconds per frame. The steady spread is 0% because the clock
quantises to 0.1 ms and the repeats land on the same tick; the opening spread
is 33% on 2048's step (0.3 vs 0.4) and 20% on physics' (1.1 vs 1.3), which is
one tick either way.

### Against the old numbers

The numbers this directory used to quote were game2048 0.4 / 0.1, physics
1.2 / 0.1, blank ~0. They are **confirmed as opening-window medians** — 0.3-0.4
and 1.1-1.3 are the same ticks — but they are **not steady state**:

- game2048 steady is 0.6 / 0.2, not 0.4 / 0.1.
- physics steady is 0.8 / 0.1, not 1.2 / 0.1. The 1.2 was JIT warmup.

### Checks that passed

- `hidden=false`, `visibility=visible` on every run.
- `draw_per_step = 1.000` and `draw_real = 300` of 300 on game2048 and physics:
  the renderer really drew every frame.
- game2048 canvas at the end of the steady window: 480x360, 99 distinct
  colours, dominant share 0.42 — a real board, not a blank canvas.
- physics: 98 distinct, dominant 0.94 — background plus a few bodies.
- blank: 1 distinct colour and `draw_real = 0`. Blank is genuinely blank, and
  TurboWarp correctly skips the draw; its draw number is not comparable.
- `fps.achieved` 30.33-30.38 against `fps.target` 30: the frame loop is
  rAF-paced and vsync-capped, so the live window cannot show headroom. That is
  what the batch probe is for.

## Comparison table

```sh
node compare.js [--fixtures DIR] [--results DIR] [--bench PATH] [--frames N] [--repeat R]
```

Reads `results/<project>.json` (written by `bench.js --json`), runs `bench
engine` and `bench replay` on the matching fixture `--repeat` times, and prints
one table. `--fixtures` defaults to `%TEMP%` and holds `cur_2048`,
`out_physics` and `out_blank`.

Measured 2026-12-21, best of 8, 120 frames:

| project | TW step | TW draw | TW step-only | TW draw hot | ours engine | ours render | step ratio | draw ratio | total ratio | TW targets |
|---|---|---|---|---|---|---|---|---|---|---|
| game2048 | 0.600 | 0.200 | 0.103 | 0.034 | 0.310 | 8.800 | 3.0x | 255.8x | 15.2x | 11->48 |
| physics | 0.800 | 0.100 | 0.427 | 0.010 | 3.155 | 0.993 | 7.4x | 97.4x | 5.2x | 6->7 |
| blank | 0.000 | 0.000 | ~0 | 0.006 | 0.007 | 0.315 | — | 50.0x | — | 2->2 |

C runtime spread across the 8 repeats: engine 6.8% / 4.5% / 28.6%, render
1.8% / 4.3% / 4.1%. Blank's engine spread is one clock tick on a 0.007 ms
number and means nothing.

Read it as:

- **step ratio** is our engine against TurboWarp's VM with the draw removed.
  This is the interpreter comparison.
- **draw ratio** is our software rasteriser against TurboWarp's GPU draw. See
  the caveat below before quoting it.
- **total ratio** is our engine + render against TurboWarp's whole step, which
  is the number that decides whether we hit 30 fps.

## Caveats

- **TurboWarp's draw number is CPU submission time, not GPU time.**
  `renderer.draw()` issues WebGL commands and returns; the GPU executes them
  asynchronously. The 0.034 ms draw on game2048 is the cost of queueing the
  frame, not of drawing it. A GPU-bound project could show a tiny draw number
  and still miss its frame rate. Treat the draw ratio as a lower bound on
  TurboWarp's render cost, not a like-for-like renderer comparison.
- **game2048's comparison is confounded by a clone leak in our engine.** Over
  800 frames `bench leak` shows our targets going 11 -> 209 and threads 6 -> 440,
  monotonically, with step time rising from 1.0 ms to 29 ms. TurboWarp plateaus
  at about 50 targets and 0.55-0.60 ms from frame 140. So at the steady window
  our engine is simulating roughly twice as many targets as TurboWarp, which
  inflates the 3.1x step ratio. The physics and blank comparisons are clean.
  This is a defect in `c/src` or `stdlib/`, not in this harness.
- **These runs are idle.** No input is delivered, so game2048 sits on its intro
  and then its board, and physics runs its default scene. A project that waits
  for input measures almost nothing in either runtime. Both sides measure the
  same idle window, so the comparison is like for like, but neither is
  gameplay.
- **The packager writes a sandboxed iframe that Chromium blocks under
  `file://`.** The VM still runs in the main frame and frames still advance, so
  the numbers are valid; `bench.js` filters that console message out of
  `page_errors`.
- **`--repeat` reloads the page** rather than restarting the VM, because
  `greenFlag()` does not reset variables or clones. Each repeat therefore
  measures the same window from the same state.

## Files

- `pack.js` — `.sb3` -> standalone TurboWarp HTML
- `bench.js` — time a packed HTML; writes the JSON that `compare.js` reads
- `compare.js` — TurboWarp against `bench engine` / `bench replay`
- `results/` — the JSON behind the tables above, plus the per-frame curves
