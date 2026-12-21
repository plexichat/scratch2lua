# bench — end-to-end performance harness

Measures what a real Scratch project actually does on this machine: frames per
second, the frame split into engine step / trace parse / render / audio, peak
memory and startup time. Every number comes from the shipping components — the
C Lua engine for the step, `src/host/host_render.c` for the pixels,
`src/host/host_audio.c` for the mixer — so a change that looks good here is a
change that moves the product.

This is the authority for "does the project hit its frame rate". Microbenchmarks
of the interpreter belong to the engine lane; this harness measures projects.

## Build

```sh
cmake -S bench -B build/bench -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build/bench
```

The binary is `build/bench/bench.exe`. It links the host modules directly
(`host_project`, `host_frame`, `host_render`, `host_image`, `host_audio`) and the
engine sources from `c/src`, minus the engine's own `main.c` and `sb3.c`.

## Workloads

```
bench replay <project-dir> --trace FILE [--frames N] [--scale S]
             [--no-pen] [--no-bubbles] [--repeat R] [--json]
bench engine <project-dir> [--frames N] [--repeat R] [--json]
bench windowed <project-dir> --trace FILE [--frames N] [--scale S] [--repeat R] [--json]
bench leak <project-dir> [--frames N] [--every K] [--repeat R] [--by-target] [--json]
bench micro <raster|pen|audio|targets> <project-dir> [--frames N] [--scale S]
            [--trace FILE --at N]
bench profile <project-dir> [--frames N] [--repeat R] [--hz H] [--top N]
              [--dump N] [--json]
bench all --root DIR [--frames N] [--repeat R]
```

- **replay** — reads a recorded `trace.jsonl` and drives the renderer and mixer
  from it. No engine. This is the render cost.
- **engine** — runs `project.lua` in-process and times `scratch.step()` only.
  This is the interpreter cost with the real stdlib.
- **leak** — steps the live engine through `s2l_engine_step` and reads threads,
  targets and clones from `s2l_host_frame` every frame, so a growing runtime is
  a curve rather than a point. Reports peak counts, growth per second of play,
  and the frame at which the step crosses 16.7 ms. `--json` emits one object per
  frame. This is the mode for "does it still hold 60 fps after two minutes".
- **windowed** — the windowed host's frame, without a window. It renders the
  stage at 1:1, clears a client buffer, nearest-neighbour zooms the stage into
  it beside the debug panel, draws the UI and presents, timing each phase. Use
  it for any fps figure that describes what the windowed host shows; `replay`
  renders at output resolution and is a different pipeline.
- **micro raster** — every target visible at its origin, rendered repeatedly.
- **micro pen** — 64 pen segments per frame, the mast3d order of magnitude.
- **micro audio** — four concurrent voices mixed per frame.
- **micro targets** — renders each target alone and reports its share of the
  frame, plus the fixed per-frame overhead (clear, pen composite, present) and
  the whole frame as recorded. With `--trace FILE --at N` it profiles a real
  recorded frame, so costumes, sizes and visibility are the project's.
- **leak** — steps the live engine through `s2l_engine_step` and reads threads,
  targets and clones from `s2l_host_frame` every frame, so a growing runtime is
  a curve rather than a point. See "The leak curve" below.
- **all** — the four real projects at 1x and 2x, engine and render, in one table.
- **profile** — where the engine step goes. A low-priority thread suspends the
  engine thread on a fixed interval, walks the VM's frame chain and records the
  innermost Lua function, its source line, and whether the VM was inside a C
  function. The result is a statistical profile of the step attributed by file
  (stdlib vs project), by function and by line, with an inclusive table on top.
  `--hz` sets the sampling frequency, `--top` the rows per table, `--dump N`
  prints the first N raw stacks. See "Profiling the step" below.

`--renderer cpu|gpu` selects the backend. `gpu` reports that no GPU backend is
linked until the D3D11 path lands.

## Reading the numbers

The replay and engine phases are sequential and share no state beyond the frame
data, so `engine_ms + render_ms + audio_ms` is the live frame time. `bench all`
prints that sum.

**Repeatability.** Other agents share this device, so the harness raises its own
priority and reports the best of N repeats alongside the median and the spread.
Contention can only add time, so the best run is the cleanest estimate of the
code's own cost; a wide spread means the machine was busy and the run should be
repeated. `--repeat 5` is the default for anything quoted in a report.

**Peak memory** is `PeakWorkingSetSize` for the whole process, so it includes the
engine, the decoded assets and the costume cache.

## The leak curve

`bench leak` answers "does the runtime grow, and what does the growth cost". It
opens the project once, calls `s2l_engine_step` in a loop and reads
`thread_count`, `target_count` and `clone_count` from `s2l_host_frame` after
every step, timing the step itself. `--every K` sets the sampling interval for
the table; `--json` emits one object per frame and ignores `--every`.

- `--repeat R` runs the whole curve R times from a fresh engine and reports the
  best, median and worst `step_ms` per frame with the spread. It also compares
  the thread, target and clone counts across repeats and prints `counts_stable`.
  Counts are deterministic, so a `false` there is an engine bug, not noise.
- `--by-target` counts live threads and clones per sprite at the last sampled
  frame, which is what names a leak. In `--json` it adds one extra object at the
  end, `{"frame":N,"by_target":[{"sprite":...,"threads":...,"clones":...}]}`.
- The summary reports the frame where the step crosses 16.7 ms (60 fps) and
  33.0 ms (30 fps), and the growth in threads and targets per second of play.

A single-repeat run streams its records as it steps and flushes each line, so a
segfault leaves the last completed frame on disk. A repeated run has to collect
all repeats before it can compare them, so a crash there loses the whole curve —
use a single repeat when hunting a crash.

**A curve that plateaus is not a leak.** Scratch caps a project at 300 clones;
`create_clone` past the cap does nothing. 2048 reaches the cap at frame 1200 and
then holds 642 threads, 310 targets and 300 clones for the rest of a 6000-frame
run, so the cost is a permanent floor rather than unbounded growth. Read the
plateau and the growth rate separately.

**The windowed present is DIB-backed, and the bench models that.** `bench
windowed` copies the client buffer into a DIB section and blits it, which is
what `host_window_present` does. It also prints a worst-case line that blits
into a device-format bitmap instead: GDI converts per pixel on that path and it
is an order of magnitude slower, so the two lines bracket what a window DC can
cost. Quote the first line; the second is the floor if the driver falls back.

## Profiling the step

`bench profile` answers "where does the engine step go" without touching the
engine. It samples the VM's own call stack from a second thread: the sampler
suspends the engine thread, walks `L->vmframe` for the running `lua_State`, and
records the innermost frame's proto name, source line and opcode, plus whether
the VM was inside a C closure (`L->cfuncname`).

Attribution rules, because they decide how to read the table:

- A sample where the innermost Lua frame sits on a call opcode is attributed to
  the **callee**: a C closure means the time is that C function's, a Lua closure
  means the sample landed in `vm_run_closure`'s setup and the time is the
  caller's call cost. Reading `cfuncname` alone would blame the nearest
  enclosing C function — `pcall`, for every custom block — for all of it.
- `(c) <call overhead>` is time in `call_c`'s prologue or the result-copying
  epilogue with no C function active.
- `of which Lua call setup` is the share of the frame spent entering a Lua
  callee, i.e. pure VM call overhead.

Two things make the sampler safe rather than merely lucky. `SuspendThread` does
not stop the target synchronously, so a frame can be popped and its stack slot
reused between the suspend and the read; every frame's proto is therefore
checked against the set of protos the VM has compiled, and a frame outside its
state's C stack ends the walk. Without that check the sampler segfaults on a
project that allocates enough to keep the collector busy.

Sampling is statistical: percentages carry about `1/sqrt(samples)` of noise, and
the sampler perturbs the run it measures. Compare the `step` line against
`bench engine` on the same project to see the overhead — it is about 1.5% at
1 kHz on a 3 ms frame and about 7% on a 0.2 ms frame, where the suspend/resume
cost is a larger share of the interval.

## Trace files

A trace is `docs/SPEC.md` 4.1 plus the host fields in `src/host/host_engine.h`.
Generate one from a decompiled project with the engine:

```sh
cd out_2048
S2L_FRAMES=60 S2L_TRACE=1 S2L_TRACE_PEN=full slc exec main.lua > bench_trace.jsonl
```

`S2L_TRACE_PEN=full` records pen geometry; without it the trace carries only pen
counts and the renderer has nothing to draw.

## Known gaps

- The engine workload drives `scratch.run(project, {frames = N})`, which builds
  no per-frame snapshot, so it measures the simulation alone. The host's
  snapshot serialisation is a separate line item; on Mast 3D it is larger than
  the render (see `bench/turbowarp/README.md` and the SCRA-4 report).
- `bench all` expects `out_2048`, `out_physics`, `out_mast3` and `out_blank`
  under `--root`, each with a trace next to it. Mast 3D is measured but flagged:
  the engine cannot run it yet (the GC `objset_grow` defect), the 60-frame
  window is an idle menu, and the scratch-vm reference capture is broken, so its
  numbers are not comparable until all three are fixed.
- **The engine segfaults in the GC mark phase on long runs.** `bench leak` on
  `out_physics` dies at frame 210 every time (211 frames), and 2048 dies at a
  frame that moves between runs. gdb puts the fault in `process_marks` under
  `gc_full`, reached from `gc_alloc` inside `vm_exec`. Until that is fixed no
  long-run criterion can be met, and `bench leak` is the harness that shows it.

## TurboWarp reference

`bench/turbowarp/` packs a project into a standalone TurboWarp HTML and times it
in Chromium on this machine, so the C runtime's numbers can be compared against
the reference that matters. See its README for the install and run lines, and
for the measured gap per project.

