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

- Node 20+ (tested on 24.12).
- `cmake`, `ninja` (or a working Makefiles generator), `gcc`, and `make`
  (`mingw32-make` on Windows) to build `scratchhost`, `s2l-verify`, `bench` and
  `bin/s2l`.
- Lua 5.4 for the decompiled projects and the fuzzer
  (`~/.capy/work/ref/lua.exe` here; override with `--lua`).
- The four real projects at `~/.capy/work/ref/real/`
  (`blank.sb3`, `game2048.sb3`, `physics.sb3`, `mast3d.sb3`; override with
  `--real`).
- `scratch-vm` 5.0.300 and its dependencies in a `node_modules` directory
  (`~/.capy/work/ref/node_modules`; override with `--vm-root`). Used by
  ref-capture and by the fuzzer's scratch-vm reference runner.
- `playwright` and `pngjs` for ref-capture
  (`~/.capy/work/ref/refcap-warp/node_modules`; override with
  `--capture-node-modules`). The suite creates the gitignored junction
  `src/host/tools/ref-capture/node_modules` if it is missing.
- `@turbowarp/packager` and `playwright` for the TurboWarp comparison
  (`~/.capy/work/turbowarp/node_modules`; override with `--tw-node-modules`).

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
     - mast3d's frame 0 takes about 25 seconds of texture decompression, and
       `--frames 40` hits the known C VM segfault (SCRA-16). The suite runs
       frame 0 (`--frames 1 --repeat 1`) and a 30-frame run (`--frames 30
       --repeat 1`, retried up to three times if the C VM crashes) and derives
       the frames 1-29 steady step as
       `(30 * thirty_frame_average - frame0) / 29`. Both runs use the same
       `bench engine --fencing` harness; the derivation is reported in the
       report and in `perf/mast3d_engine.json`. A 40-frame run that survives
       would still average ~25 seconds of frame 0 over 40 frames, so it is
       not the steady number. The subtraction is noisy because frame 0 is
       ~25 s and the steady frames total ~3 s; the report shows the raw frame
       0 and 30-frame numbers alongside the derived value;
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

## Current numbers (2026-12-22, `7db169d`)

Capture, parity, motion, pen and fuzz numbers are from the full suite run on
`64c7c24` (the source is identical to `7db169d`; the only later commit is this
suite). The performance table is a fresh targeted run on `7db169d` with
regenerated game2048 and mast3d captures and fresh decompiles.

### Capture profile

blank, game2048 and mast3d regenerate deterministically: `expected.json` holds
the hashes from the first run and the second run matches every project, trace,
frame and profile hash. **physics does not**: its trace, counts and profile
hash are identical, but frame 0 occasionally comes out as the bare backdrop
(1 unique colour, 0% coverage) instead of the 59-colour, 1.69%-coverage frame
the reference normally has. The suite therefore reports `verify FAIL` for
physics (`ref_0000.png: 1 unique colours; coverage 0.00%`) and two profile
mismatches (`frames_sha256`, frame 0 hash). This is a first-frame asset-load
race in the committed ref-capture tool (SVG skins are still loading when frame
0 is drawn); it is reported here, not fixed, because the suite is scoped to
`tests/` and the tool belongs to the host lane.

| project | frames | profile | verify | pen ops | targets | threads max | clones max |
|---|---|---|---|---|---|---|---|
| blank | 60 | PASS | PASS | 0 | 2 | 0 | 0 |
| game2048 | 60 | PASS | PASS | 0 | 12 | 10 | 5 |
| physics | 60 | FAIL (frame 0) | FAIL (frame 0) | 12,450 | 7 | 4 | 1 |
| mast3d | 60 | PASS | PASS | 2,504,510 | 21 | 5 | 0 |

### Parity (host vs regenerated scratch-vm reference)

With the reference capture as it came out of this run (physics frame 0 blank),
blank, game2048 and mast3d pass every compare gate on both renderers; physics
fails the regions gate at `(380,0)` frame 0 with 0.950, because the reference
frame is blank while the host draws the scene:

| project | renderer | MAE mean | pct over tol | worst cell | coverage delta | gates |
|---|---|---|---|---|---|---|
| blank | cpu | 0.2011 | 0.304% | 0.128 at (240,180) f0 | 0.00081 | all PASS |
| blank | gpu | 0.2011 | 0.304% | 0.128 at (240,180) f0 | 0.00081 | all PASS |
| game2048 | cpu | 0.0132 | 0.021% | 0.050 at (260,180) f22 | 0.00025 | all PASS |
| game2048 | gpu | 0.0164 | 0.023% | 0.050 at (180,220) f20 | 0.00041 | all PASS |
| physics | cpu | 0.7908 | 0.664% | 0.950 at (380,0) f0 | 0.00128 | regions:FAIL, rest PASS |
| physics | gpu | 0.7905 | 0.664% | 0.950 at (380,0) f0 | 0.00129 | regions:FAIL, rest PASS |
| mast3d | cpu | 0.2247 | 0.144% | 0.080 at (80,220) f0 | 0.00986 | all PASS |
| mast3d | gpu | 0.2444 | 0.144% | 0.080 at (80,220) f0 | 0.00987 | all PASS |

When the physics capture has content on frame 0 (the earlier regenerated
capture in this session), physics passes every gate: MAE 0.7856 CPU / 0.7854
GPU, pct_over_tol 0.646%, worst cell 0.505 at `(420,0)` frame 0, coverage
delta 0.00100/0.00101. The current failure is therefore caused by the blank
frame 0 reference, not by a renderer regression.

Stale numbers that do not reproduce with the regenerated captures:

- The pre-fix physics capture (845 pen ops) fails the region gate at
  `(380,0)` with 0.950. The regenerated physics capture with content on frame 0
  (12,450 pen ops) passes at `(420,0)` with 0.505; the current blank-frame-0
  capture fails at `(380,0)` for the capture-race reason above.
- The `b00cd6f` commit message quotes mast3d frame 5 MAE 4.00 and
  pct_over_tol 0.045. With the regenerated capture the 60-frame means are
  MAE 0.2247 CPU / 0.2444 GPU and pct_over_tol 0.144%; all gates pass.

Motion gates pass on both renderers for all four projects. Worst raw errors:
blank 3.69 px, game2048 104.30 px (offset-corrected 66.09 px), physics
0.77 px, mast3d no visible sprite targets.

Pen gate: physics passes 5,605/5,605 lines and 767/767 dots on both renderers.
mast3d is not run by default (see `--pen` above).

### Performance vs TurboWarp

One run on current main (`d811193` plus this suite; timings move with machine
load; the suite re-measures). Step is `bench engine --fencing`; draw and frame
are `bench windowed --renderer gpu --no-ui` (best repeat). The windowed frame is
the render+present path and does not include the engine step; the TurboWarp
steady frame is step + draw (the 0.600 + 0.200 = 0.800 ms headline from SCRA-4).

| project | side | step ms | draw ms | frame ms | notes |
|---|---|---|---|---|---|
| game2048 | TurboWarp steady | 0.600 | 0.200 | 0.800 | 120 frames, skip 180, 3 repeats; frame = step + draw; draw is inside step |
| game2048 | TurboWarp batch | 0.1000 | 0.0375 | — | step excl draw / draw hot |
| game2048 | scratch2lua | 0.789 | 0.464 | 0.646 | engine 300f x 3 (median 0.789, best 0.781, spread 2.0%); windowed 60f x 3 GPU --no-ui (render 0.464, present 0.181) |
| mast3d | TurboWarp steady | 8.600 | 0.100 | 8.700 | 120 frames, skip 180, 3 repeats; frame = step + draw; draw is inside step |
| mast3d | TurboWarp batch | 8.5699 | 0.0051 | — | step excl draw / draw hot |
| mast3d | scratch2lua | 83.661 | 1.423 | 1.756 | engine: frame 0 25,609.0 ms + 30f average 934.5 ms (frames 1-29 derived 83.661 ms); windowed 60f x 3 GPU --no-ui (render 1.423, present 0.333) |

Ratios (ours / TurboWarp):

| project | step vs TW steady | step vs TW batch | draw vs TW steady | draw vs TW batch | frame vs TW steady |
|---|---|---|---|---|---|
| game2048 | 1.32x | 7.89x | 2.32x | 12.37x | 0.81x |
| mast3d | 9.73x | 9.76x | 14.23x | 279.02x | 0.20x |

The `scratch2lua` step is measured on simulation alone (`bench engine
--fencing`, no snapshot); the `draw` and `frame` columns are the windowed
GPU path replaying the 60-frame capture trace, the best of the repeats.

- **game2048 step** is 0.789 ms median / 0.781 ms best here (1.32x TurboWarp's
  0.600 ms steady step). SCRA-4's 0.604 ms headline was measured on a quieter
  machine and an earlier tree; it does not reproduce in this run, which was
  taken with the device at 100% load from other lanes. The previous suite
  published 2.896 ms because it used `bench leak`, which includes the live
  snapshot; that number is withdrawn. A repeat on `7db169d` before PR #17
  measured 0.732 ms median; code changes can move this number by a few
  percent.
- **game2048 windowed frame** is 0.646 ms (0.464 ms render + 0.181 ms
  present), against the 0.800 ms TurboWarp steady step+draw headline. The
  engine step is separate: this windowed frame does not include it.
- **mast3d step** is 83.661 ms derived steady (frames 1-29). Frame 0 is
  25,609.0 ms of texture decompression, so a 30-frame average is 934.5 ms and
  `--frames 40` segfaults after ~30 s (the known C VM crash, SCRA-16; the
  suite retries). The subtraction is noisy because frame 0 alone is ~25 s:
  repeated runs in this session have given 84-138 ms derived steady from the
  same harness, so treat this as an approximate steady step, not a 1%
  measurement; the raw `perf/mast3d_engine.json` values are recorded. SCRA-14's
  20.31 ms was measured on `b0dc19c`; it does not reproduce on current main
  with a fresh decompile. The decompiler fix `ce6e7ac` (numeric list indices)
  landed after that measurement and changes Mast 3D's texture decode/fill
  workload; the current steady step is several times higher.
- **mast3d windowed frame** is 1.756 ms (1.423 ms render + 0.333 ms present),
  against the 8.700 ms TurboWarp steady step+draw headline; again, this is the
  draw path only and does not include the engine step.

Caveats:

- The windows are not identical. TurboWarp is measured at steady state
  (frames 180-299). Our game2048 engine is the 300-frame average (includes the
  opening); our mast3d engine is the derived frames 1-29 average because
  frame 0 is dominated by texture decompression. Our windowed render replays
  the 60-frame capture trace (frames 0-59) with the GPU renderer and no UI, so
  it is an opening-window render number, not a steady-state one.
- `bench leak` is deliberately not part of the comparison: it steps through
  `s2l_engine_step` and builds the live `s2l_host_frame` snapshot every frame,
  which neither `bench engine` nor TurboWarp's step does. It inflates our
  game2048 step about 3.7x (2.896 ms vs 0.789 ms on this run) and must not be
  quoted in the TurboWarp comparison.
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

Seed 20261222, 40 generated cases, 10 frames, trace seed 12345. The 15 failures
found on the first run were saved to `tests/comparison/fuzz/corpus/` and are
fixed; they now replay as passing regression cases (0 failing corpus cases, 0
new failures):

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

- The current run exits **1**: the physics capture race fails verify and the
  profile check, and the blank frame 0 reference fails the physics regions
  gate. All 15 saved fuzz corpus cases pass; a new fuzz failure fails the suite
  (and `--strict-fuzz` still treats any future known failure as fatal).
- `expected.json` is deterministic (no timestamps or absolute paths). It is
  tied to this machine's toolchain: Node, Playwright, Chromium, scratch-vm and
  WebGL renderer strings are part of the profile hash. On a different machine
  the profile check will fail until you review the diff and run
  `--update-profile`.
- Captures are regenerated on every run; `--skip-captures` reuses the
  captures already under `--work/capture` (useful with `--skip-render` while
  iterating on the report).
- `report.json` contains the full per-project compare/motion JSON, profile
  hashes, performance records and fuzz results; `report.md` is the printed
  summary.
