# C runtime host for scratch2lua

The window a Scratch project runs in, its debug controls, the offscreen frame
renderer, and one-project `.exe` packaging. Everything here is C11 built with
MinGW or clang for Windows x86_64; nothing on this path is Python or Node. The
only Node in the tree is `tools/ref-capture`, which drives upstream
scratch-vm in a headless browser to produce reference frames for tests.

`docs/SPEC.md` is normative for the project format, the trace format and the
engine contract. This directory adds the host.

## Frame sources

The renderer never simulates Scratch. It draws a `host_frame` (see
`host_frame.h`) produced by one of two frame sources:

- **engine** — the C Lua engine owned by the engine thread, through the
  interface in `host_engine.h`. Live play (window or offscreen) uses this.
- **replay** — a recorded `trace.jsonl` (`docs/SPEC.md` 4.1 plus the host
  fields documented in `host_engine.h`).

Window mode and offscreen mode consume the same frame source through the same
renderer, so frame N of `--window` and frame N of `--out dir/` are identical
pixels. Timing in the frame source never depends on wall clock, so opening the
window cannot change the simulation.

## Files

| File | Role |
|---|---|
| `host_json.[ch]` | minimal JSON DOM on top of `vendor/jsmn.h` |
| `host_zip.[ch]` | ZIP central-directory reader + `vendor/puff.c` inflate |
| `host_project.[ch]` | `.sb3` / project-directory loader: targets, costumes, sounds, assets |
| `host_frame.[ch]` | the frame model + `trace.jsonl` parser |
| `host_image.[ch]` | PNG/JPEG/GIF decode and SVG rasterisation (`stb_image`, `nanosvg`) |
| `host_audio.[ch]` | WAV/MP3 decode + mixer + WinMM output (`minimp3`) |
| `host_render.[ch]` | software renderer: stage, costumes, effects, pen canvas, bubbles |
| `host_win32.[ch]` | window, presentation, input, fixed-step clock |
| `host_ui.[ch]` | debug overlay, target inspector, thread list, help |
| `host_main.c` | CLI: `run`, `render`, `build`, `version` |
| `host_pack.[ch]` | embeds a project into a single `.exe` |
| `tools/ref-capture` | Node + headless Chromium reference frames from scratch-vm |
| `tools/s2l-verify` | C comparator: per-frame pixel metrics and gates |
| `tests/` | C test programs for image, audio, zip, project, renderer |

## Build

From the repository root, with a MinGW toolchain on `PATH` (shell is git-bash;
native tools need Windows paths, so wrap MSYS paths with `cygpath -m`):

```sh
cmake -S src/host -B build/host -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build/host
```

The default build is static (`-static`), so `scratchhost.exe` has no runtime
DLL dependencies.

## Usage

```sh
scratchhost run <project.sb3|dir> [--trace FILE] [--frames N] [--window|--no-window]
scratchhost render <project.sb3|dir> --frames N [--start-at F] --out DIR
scratchhost build <project.sb3> -o Game.exe
```

Debug hotkeys are listed in the window's help overlay (`H`).
