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
| `host_keymap.[ch]` | project key scan, conflict-aware debug toggle, modal input routing |
| `host_main.c` | CLI: `run`, `render`, `build`, `version` |
| `host_crash.[ch]` | crash report state, exception filter, stack/symbol dump, crash log path |
| `host_trace_source.[ch]` | live/trace/memory frame sources, rewind, line readers |
| `host_run.h`, `host_run_common.c` | run options, key-plan helpers, `parse_int`, `write_png`, startup marks |
| `host_run_offscreen.c` | offscreen renderer loop (`run_offscreen`) |
| `host_run_window.c` | windowed player (`run_window`) and sound dispatch |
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

The engine backend defaults to LuaJIT on native x86_64 (built from
`c/vendor/luajit` with make), falling back to stock Lua 5.4 (`lua54`) and then
the custom C interpreter (`slc`). Override with
`-DS2L_ENGINE_BACKEND=luajit|lua54|slc`.

## Usage

```sh
scratchhost run <project.sb3|dir> [--trace FILE] [--frames N] [--window|--no-window]
scratchhost render <project.sb3|dir> --frames N [--start-at F] --out DIR
scratchhost build <project.sb3> -o Game.exe
```

## Debug keymap

The project owns the keyboard by default. While the debug layer is closed,
every key press and release is forwarded to the project unchanged and no debug
hotkey fires. One toggle key opens the modal debug layer; while it is open the
host consumes every key for debug actions and the project receives none. The
HUD and help overlay show `DEBUG — <toggle> to return`. Esc closes the debug
layer, and only quits the window when the layer is already closed.

The toggle is chosen at project load by scanning the project for the keys it
uses (`event_whenkeypressed` hats and `sensing_keypressed` /
`sensing_keyoptions` blocks in `project.json`, or `when_key_pressed` /
`key_pressed` calls in decompiled Lua). The first unused key from the fallback
list `F1`, `F2`, `F12`, backtick, `F3`–`F11` becomes the toggle. If the project
uses every fallback key (or a `when key pressed (any)` hat), the toggle is
`Ctrl+F1`. The help overlay lists the project's keys and the chosen toggle.

While the debug layer is open:

| Key | Action |
|---|---|
| Toggle (`F1` by default, or `Ctrl+F1`) | close the debug layer |
| `Space` | pause / resume |
| `N` or `Right` | single frame step (while paused) |
| `1` `2` `3` `4` | speed 0.25x / 1x / 2x / 4x |
| `R` | restart the project |
| `O` | toggle the overlay |
| `I` | toggle the target inspector |
| `T` | toggle the thread list |
| `Tab` | select the next target |
| `B` | toggle a breakpoint on the selected target |
| `V` | pin the selected target's variables and lists |
| `L` | clear the debug log |
| `H` (or `F1` when it is not the toggle) | this help |
| `Esc` | close the debug layer |

`--overlay` and `--inspector` still show those panels at startup; `--debug`
opens the debug layer and the debugger panel at startup. The help overlay is
also available from the debug layer with `H`.
