# Comparison suite

One command regenerates the reference captures, renders the C host with both
renderers, checks the capture profile, runs the parity and motion gates,
compares performance against TurboWarp on game2048 and mast3d, and runs the
seeded differential fuzzer with its failure corpus.

```sh
node tests/comparison/run.mjs
```

The suite writes everything under `build/comparison/` (gitignored), prints the
Markdown report to stdout, and leaves `report.md` and `report.json` there.
Exit codes: **0** all gates pass, **1** a gate or profile check failed, **2**
setup error (missing tool, project or dependency).

## Requirements

- Node 20+ (tested on 24.12, 26.15 on Linux).
- `cmake`, `ninja` (or a working Makefiles generator), `gcc`, and `make`
  (`mingw32-make` on Windows) to build `scratchhost`, `s2l-verify` and
  `bin/s2l`. On Linux the host needs the X11 (`libX11`, `libXext`) and ALSA
  headers (see `src/host/README.md`). `bench` (the TurboWarp performance
  comparison) is Windows-only, so Linux runs pass `--skip-perf`; the suite
  skips building `bench` when perf is skipped or on non-Windows.
- Lua 5.4 for the decompiled projects and the fuzzer
  (`~/.capy/work/ref/lua`, or `lua.exe` on Windows; override with `--lua`).
- The four real projects at `~/.capy/work/ref/real/`
  (`blank.sb3`, `game2048.sb3`, `physics.sb3`, `mast3d.sb3`; override with
  `--real`).
- `scratch-vm` 5.0.300 and its dependencies in a `node_modules` directory
  (`~/.capy/work/ref/node_modules`; override with `--vm-root`). Used by
  ref-capture and by the fuzzer's scratch-vm reference runner.
- `playwright` and `pngjs` for ref-capture
  (`~/.capy/work/turbowarp/node_modules` or
  `~/.capy/work/ref/refcap-warp/node_modules`; override with
  `--capture-node-modules`). The suite creates the gitignored
  `src/host/tools/ref-capture/node_modules` link if it is missing.
- `@turbowarp/packager` and `playwright` for the TurboWarp comparison
  (`~/.capy/work/turbowarp/node_modules`; override with `--tw-node-modules`;
  Windows only, with `--skip-perf` it is not needed).

## Options

```
--work DIR                 output directory (default build/comparison)
--real DIR                 directory with blank/game2048/physics/mast3d .sb3
--lua PATH                 Lua 5.4 interpreter for decompiled projects
--vm-root DIR              node_modules with scratch-vm (capture + fuzz)
--capture-node-modules DIR node_modules with playwright + pngjs for ref-capture
--tw-node-modules DIR      node_modules with @turbowarp/packager + playwright
--seed N                   fuzz seed (default 20261222)
--fuzz-cases N             generated fuzz cases (default 40)
--fuzz-frames N            frames per fuzz case (default 10)
--frames N                 capture frames (default 60)
--repeat N                 performance repeats (default 3)
--only a,b                 restrict projects
--skip-build --skip-captures --skip-render --skip-perf --skip-fuzz
--pen                      also run the pen gate (slow on mast3d)
--strict-fuzz              fail on known corpus failures too
--skip-profile             skip the expected.json profile check
--update-profile           rewrite expected.json from this capture
```

`--skip-perf` is the quick path: the mast3d engine measurement runs two
frame-0 texture decodes, about a minute in total (see Performance).

## What it does

1. **Build** — `cmake` configures and builds `src/host` (`scratchhost`,
   `s2l-verify`) and `bench` (`bench`); `make CC=gcc s2l` builds `bin/s2l`.
2. **Capture** — runs the committed
   `src/host/tools/ref-capture/capture.mjs` for each project with
   `--frames 60 --fps 30 --seed 0 --vm-root <vm-root> --quiet`, then
   `verify.mjs --expect content` with per-project thresholds:
   - blank: min-unique 12, min-coverage 0.02 (the Scratch cat is content);
   - game2048: min-unique 2, min-coverage 0.004 (the intro/outro is a sparse
     two-colour board; frames 0-12 and 55-59 are below the default 12/0.02);
   - physics: min-unique 12, min-coverage 0.01 (frame 0 is 1.69%);
   - mast3d: min-unique 12, min-coverage 0.02.
3. **Profile** — computes and compares against `expected.json`:
   - `project_sha256` of the `.sb3`;
   - `trace_sha256` of `trace.jsonl`;
   - `frames_sha256` of the concatenated PNG bytes, plus every per-frame PNG
     hash;
   - `profile_sha256` of the deterministic metadata: project name/bytes/hash,
     capture config, tool versions, stage, WebGL strings, browser flags,
     counts, notes and page errors (timings, timestamps, console messages and
     absolute paths are excluded).
   A mismatch fails the run and names the differing field or frame.
   `--update-profile` rewrites `expected.json` after an intentional change to
   the reference tool, projects or toolchain.
4. **Render** — `scratchhost render <project.sb3> --trace <capture>/trace.jsonl
   --frames 60 --renderer cpu|gpu --ids --scale 1 --username player0000` for
   both renderers. A `missing-assets.txt` is passed to the compare gate when
   present.
5. **Parity** — `s2l-verify compare` with `--tol 32 --cell 20
   --cell-share-max 0.75` and per-project `--mae-max` / `--tol-share-max`:
   blank 1.0/0.02, game2048 0.5/0.005, physics 3.0/0.05, mast3d 1.0/0.02.
   The report prints MAE mean, pct over tolerance, the worst 20x20 cell and
   its frame, the mean coverage delta, and every gate verdict. A minimal
   targets-only gate trace (`trace-gate.jsonl`) is built from the capture
   trace so `s2l-verify` does not re-parse mast3d's 548 MB full trace.
   `s2l-verify motion` runs on the same gate trace and ID maps for both
   renderers.
6. **Pen (optional)** — `--pen` renders `--no-pen` frames, builds a pen-only
   trace and runs `s2l-verify pen`. Physics passes; mast3d has 2.5M pen ops
   and its pen-only trace is 230 MB, which makes the C trace parser take
   longer than 15 minutes, so it is not in the default run.
7. **Performance** — game2048 and mast3d:
   - decompile fresh with `bin/s2l decompile -O 3`;
   - `bench engine --fencing --json` for the engine step:
     - game2048 runs 300 frames with `--repeat`; the table reports the median
       repeat (`step_ms`) and the best repeat (`1000 / max_fps`) in the notes;
     - mast3d's frame 0 decodes the texture lists (~10 s here), and runs past
       ~20 frames intermittently hit the C VM's fiber allocation failure
       ("not enough memory"). The suite runs `--frames 9 --warmup 1 --repeat 1`
       (retried up to three times if the C VM fails): the warmup frame 0 is
       untimed and the 9 timed frames are the steady step directly. The
       earlier frame-0 + 30-frame subtraction is withdrawn because the second
       run's frame 0 is faster on a warm cache, which drove the derived steady
       step negative; the warmup measurement is reported in
       `perf/mast3d_engine.json`;
   - `bench windowed --trace <capture>/trace.jsonl --frames 60 --renderer gpu
     --no-ui --repeat <repeat> --json` for draw/frame. `bench windowed` repeats
     the trace replay and reports the best repeat. `frame_ms` is the windowed
     draw path (render + present; no engine step); `render_ms` is the render
     component;
   - packs the `.sb3` fresh with `bench/turbowarp/pack.js` and runs
     `bench/turbowarp/bench.js --frames 120 --skip 180 --repeat <repeat>
     --json` for TurboWarp's steady step/draw and batch probe. The TurboWarp
     steady frame column is step + draw (the 0.600 + 0.200 = 0.800 ms headline
     from SCRA-4).
   The table reports step, draw and frame for both sides and the ratios.
   `bench leak` is deliberately not used in the comparison: it steps through
   `s2l_engine_step` and builds the live `s2l_host_frame` snapshot every frame,
   which neither `bench engine` nor TurboWarp's step does.
8. **Fuzzing** — `tests/comparison/fuzz.mjs` with seed 20261222, 40 generated
   cases, 10 frames and trace seed 12345. It replays every committed corpus
   case first, then generates new cases, saves new failures to
   `tests/comparison/fuzz/corpus/`, and reports known and new failures. New
   failures fail the suite; known corpus failures are reported (use
   `--strict-fuzz` to fail on them too).

## Current numbers (2026-12-22, main `f1b104a` plus the SVG-skin capture wait, the mast3d warmup measurement and the decompiler TurboWarp-probe fix)

All four projects pass the capture profile, verify, parity, motion and fuzz
gates: the suite exits 0. The full run took ~6-9 minutes on this device
(timings move with machine load).

### Capture profile

All four projects regenerate deterministically: `expected.json` holds the
hashes from the first run and a fresh run matches every project, trace, frame
and profile hash. physics's first-frame asset-load race (frame 0 occasionally
came out as the bare backdrop because SVG skin images were still decoding when
frame 0 was drawn) is fixed in `src/host/tools/ref-capture/page/ref-capture.js`:
`warmSkins` draws until every visible target has a skin, and init also waits
for every SVG skin image to finish loading before `greenFlag` (the skin size
is known before the SVG image is decoded, so `warmSkins` alone still raced).

| project | frames | profile | verify | pen ops | targets | threads max | clones max |
|---|---|---|---|---|---|---|---|
| blank | 60 | PASS | PASS | 0 | 2 | 0 | 0 |
| game2048 | 60 | PASS | PASS | 0 | 12 | 10 | 5 |
| physics | 60 | PASS | PASS | 12,450 | 7 | 4 | 1 |
| mast3d | 60 | PASS | PASS | 2,504,510 | 21 | 5 | 0 |

### Parity (host vs regenerated scratch-vm reference)

Every project passes every compare gate on both renderers:

| project | renderer | MAE mean | pct over tol | worst cell | coverage delta | gates |
|---|---|---|---|---|---|---|
| blank | cpu | 0.2011 | 0.304% | 0.128 at (240,180) f0 | 0.00081 | all PASS |
| blank | gpu | 0.2011 | 0.304% | 0.128 at (240,180) f0 | 0.00081 | all PASS |
| game2048 | cpu | 0.0132 | 0.021% | 0.050 at (260,180) f22 | 0.00025 | all PASS |
| game2048 | gpu | 0.0164 | 0.023% | 0.050 at (180,220) f20 | 0.00041 | all PASS |
| physics | cpu | 0.8110 | 0.666% | 0.455 at (400,0) f0 | 0.00100 | all PASS |
| physics | gpu | 0.8108 | 0.665% | 0.455 at (400,0) f0 | 0.00100 | all PASS |
| mast3d | cpu | 0.2247 | 0.144% | 0.080 at (80,220) f0 | 0.00986 | all PASS |
| mast3d | gpu | 0.2444 | 0.144% | 0.080 at (80,220) f0 | 0.00987 | all PASS |

The parity table replays the reference trace through the host. Rendering the
live trace (the decompiled project executed in the engine) through the host CPU
renderer against the reference gives mast3d MAE 0.2974, pct_over_tol 0.147%,
coverage 0.53140 vs 0.54078 (delta 0.00938), worst cell 0.080 at (80,220)
frame 0; before the decompiler answered unbound runtime probes (the project
branched on "is TurboWarp?" and took resolution 12 instead of 3) the same
comparison was MAE 2.6912, pct_over_tol 2.425%, worst cell 0.535 at (360,20)
frame 0.

Stale numbers that do not reproduce with the regenerated captures:

- The pre-fix physics capture (845 pen ops) fails the region gate at
  `(380,0)` with 0.950; the regenerated physics capture (12,450 pen ops) passes
  at `(400,0)` with 0.455.
- The `b00cd6f` commit message quotes mast3d frame 5 MAE 4.00 and
  pct_over_tol 0.045. With the regenerated capture the 60-frame means are
  MAE 0.2247 CPU / 0.2444 GPU and pct_over_tol 0.144%; all gates pass.

Motion gates pass on both renderers for all four projects. Worst raw errors:
blank 3.69 px, game2048 104.30 px (offset-corrected 66.09 px), physics
0.77 px, mast3d no visible sprite targets.

Pen gate: physics passes 5,605/5,605 lines and 767/767 dots on both renderers.
mast3d is not run by default (see `--pen` above).

### Performance vs TurboWarp

One run on main `f1b104a` with the SVG wait, warmup measurement and decompiler
fix (timings move with machine load; the suite re-measures). Step is `bench
engine --fencing`; draw and frame are `bench windowed --renderer gpu --no-ui`
(best repeat). The windowed frame is the render+present path and does not
include the engine step; the TurboWarp steady frame is step + draw.

| project | side | step ms | draw ms | frame ms | notes |
|---|---|---|---|---|---|
| game2048 | TurboWarp steady | 0.600 | 0.200 | 0.800 | 120 frames, skip 180, 3 repeats; frame = step + draw; draw is inside step |
| game2048 | TurboWarp batch | 0.1031 | 0.0344 | — | step excl draw / draw hot |
| game2048 | scratch2lua | 0.460 | 0.425 | 0.554 | engine 300f x 3 (median 0.460, best 0.449, spread 6.5%); windowed 60f x 3 GPU --no-ui (render 0.425, present 0.129) |
| mast3d | TurboWarp steady | 8.400 | 0.100 | 8.500 | 120 frames, skip 180, 3 repeats; frame = step + draw; draw is inside step |
| mast3d | TurboWarp batch | 8.4197 | 0.0053 | — | step excl draw / draw hot |
| mast3d | scratch2lua | 294.344 | 1.412 | 1.737 | engine 9f x 1 after 1 warmup (frame 0 texture decode untimed); windowed 60f x 3 GPU --no-ui (render 1.412, present 0.325) |

Ratios (ours / TurboWarp):

| project | step vs TW steady | step vs TW batch | draw vs TW steady | draw vs TW batch | frame vs TW steady |
|---|---|---|---|---|---|
| game2048 | 0.77x | 4.46x | 2.13x | 12.35x | 0.69x |
| mast3d | 35.04x | 34.96x | 14.12x | 266.42x | 0.20x |

The `scratch2lua` step is measured on simulation alone (`bench engine
--fencing`, no snapshot); the `draw` and `frame` columns are the windowed
GPU path replaying the 60-frame capture trace, the best of the repeats.

- **game2048 step** is 0.460 ms median / 0.449 ms best here (0.77x TurboWarp's
  0.600 ms steady step). The previous suite published 2.896 ms because it used
  `bench leak`, which includes the live snapshot; that number is withdrawn.
  Timings move with machine load; code changes can move this number by a few
  percent.
- **game2048 windowed frame** is 0.554 ms (0.425 ms render + 0.129 ms
  present), against the 0.800 ms TurboWarp steady step+draw headline. The
  engine step is separate: this windowed frame does not include it.
- **mast3d step** is 294.344 ms measured directly with `bench engine --frames 9
  --warmup 1 --fencing`: frame 0's texture decompression is an untimed warmup
  frame and the 9 steady frames are timed. This run was taken under machine
  load (an earlier run on the same code measured 174.260 ms with TurboWarp at
  5.700 ms). The decompiler fix makes the project take its TurboWarp resolution
  branch (3 instead of 12), which multiplies the textured-fill pen ops (~16x);
  before the fix the same measurement was 42.211 ms. The previous suite derived
  the step by subtracting a separate frame-0 run from a 30-frame average, which
  went negative on this tree (frame 0 10,307.211 ms vs 30-frame average
  285.763 ms) and was noisy; 20+ frame runs also intermittently fail with the
  C VM "not enough memory" fiber allocation error (SCRA-16). The 294.344 ms is
  a single 9-frame run, so treat it as an approximate steady step; the raw
  `perf/mast3d_engine.json` values are recorded.
- **mast3d windowed frame** is 1.737 ms (1.412 ms render + 0.325 ms present),
  against the 8.500 ms TurboWarp steady step+draw headline; again, this is the
  draw path only and does not include the engine step.

Caveats:

- The windows are not identical. TurboWarp is measured at steady state
  (frames 180-299). Our game2048 engine is the 300-frame average (includes the
  opening); our mast3d engine is 9 steady frames after one untimed warmup
  frame because frame 0 is dominated by texture decompression. Our windowed
  render replays the 60-frame capture trace (frames 0-59) with the GPU
  renderer and no UI, so it is an opening-window render number, not a
  steady-state one.
- `bench leak` is deliberately not part of the comparison: it steps through
  `s2l_engine_step` and builds the live `s2l_host_frame` snapshot every frame,
  which neither `bench engine` nor TurboWarp's step does. It inflates our
  game2048 step several-fold (2.896 ms vs 0.460 ms on this run) and must not
  be quoted in the TurboWarp comparison.
- TurboWarp's `draw` is CPU submission time for WebGL commands; the GPU runs
  asynchronously. Our `draw` is `windowed.render_ms` (CPU-side render) and
  `frame` adds `present_ms`; the two draw numbers are not like-for-like.
- game2048's `bench engine` uses `--fencing` (the host and TurboWarp default).
  TurboWarp's checks end the window at about 50 targets and 120 threads;
  without fencing our clone count grows further, so the step is
  fencing-sensitive.
- mast3d's engine step is dominated by the Lua runtime executing 2.5M pen ops
  and the textured fill per frame; TurboWarp compiles the same project to
  JavaScript. The ratio reflects the interpreter/workload gap, not the
  renderer.

### Differential fuzzing

Seed 20261222, 40 generated cases, 10 frames, trace seed 12345. The generator
covers numeric/string/list operators and coercion, control flow, custom blocks
(including recursion, boolean parameters and `stop this script`), clones,
warp loops, pen and list growth. The 15 failures found on the first run were
saved to `tests/comparison/fuzz/corpus/` and are fixed; they now replay as
passing regression cases (0 failing corpus cases, 0 new failures):

| class | cases | root cause and fix |
|---|---|---|
| A: native `%` with zero divisor | 0003, 0023, 0027, 0029, 0031 | Decompiler emitted native `%`; Lua raises `attempt to perform 'n%0'`. A dynamic divisor is now emitted as a float expression (`+ 0.0`) so Lua takes its float modulo path and returns NaN like Scratch, while nonzero literals keep the native integer form. |
| B: NaN coercion at operator boundaries | 0004, 0013, 0018, 0021, 0032, 0034, 0037 | Scratch applies `Cast.toNumber(NaN)=0` at every operator input; native Lua propagated NaN (`math.floor(NaN)` -> null vs Scratch 0; `Infinity / NaN` -> NaN vs Infinity). The decompiler wraps NaN-capable numeric subexpressions in `scratch.num(...)` at arithmetic boundaries, coerces round/repeat counts, and uses Scratch comparison helpers when an operand can be NaN. |
| C: `table.concat` number formatting | 0011, 0018, 0037 | Lua `tostring` gives `nan`, `0.0` and 14-digit precision; Scratch gives `NaN`, `0` and shortest round-trip precision. `data_listcontents` now emits `scratch.list_contents(...)`, and join with a numeric operand uses `scratch.join(...)`. |
| D: size clamp oracle mismatch | 0010, 0013, 0021, 0024 | Decision: fixed the oracle rather than accepting the difference. Headless scratch-vm has no renderer, and its old patch clamped size to the logical `[1, 1000]` range, ignoring the costume dimensions that Scratch's renderer clamp uses and the Lua runtime implements (the fuzz projects' 1x1 placeholder costume clamps size 1 to 100 in the runtime). `tests/harness/run_sb3.js` now applies the same min/max costume-dimension clamp the runtime and renderer use, using costume `w`/`h` from `project.json`, with raw size as fallback when dimensions are unknown. |

Known corpus failures are reported on every run; a new failure fails the suite.
Two earlier failures (0009 native `%` and 0035 wait boundary) no longer
reproduce on `64c7c24` after the repeat-loop yield and list-index fixes.

## Reproducibility notes

- The current run exits **0**: all four projects pass the capture profile,
  verify, parity, motion and fuzz gates. All 15 saved fuzz corpus cases pass; a
  new fuzz failure fails the suite (and `--strict-fuzz` still treats any future
  known failure as fatal).
- `expected.json` is deterministic (no timestamps or absolute paths). It is
  tied to this machine's toolchain: Node, Playwright, Chromium, scratch-vm and
  WebGL renderer strings are part of the profile hash. On a different machine
  the profile check will fail until you review the diff and run
  `--update-profile`, or pass `--skip-profile` to skip the check and report the
  profile as `SKIPPED` (the `comparison` CI job does this on windows-latest).
- `expected.json` was refreshed on Linux (denex, Node 26.15.1, Chromium 161) on
  2026-12-30. The trace hashes match the Windows capture; frame hashes differ
  on blank, physics and mast3d (SVG/PNG rasterisation differs between Linux
  and Windows Chromium; game2048 matches byte-for-byte) and
  `profile.versions.node` differs. Parity, motion and fuzz pass on Linux with
  the refreshed reference, and Windows CI is unaffected because it runs with
  `--skip-profile`.
- Captures are regenerated on every run; `--skip-captures` reuses the
  captures already under `--work/capture` (useful with `--skip-render` while
  iterating on the report).
- `report.json` contains the full per-project compare/motion JSON, profile
  hashes, performance records and fuzz results; `report.md` is the printed
  summary.
