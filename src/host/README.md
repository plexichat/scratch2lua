# C runtime host for scratch2lua

The window a Scratch project runs in, its debug controls, the offscreen frame
renderer, and one-project executable packaging. Everything here is C11 built
with MinGW or clang for Windows x86_64, or gcc/clang for Linux x86_64; nothing
on this path is Python or Node. The only Node in the tree is
`tools/ref-capture`, which drives upstream scratch-vm in a headless browser to
produce reference frames for tests.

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
| `host_audio.[ch]` | WAV/MP3 decode + mixer + WinMM/ALSA output (`minimp3`) |
| `host_render.[ch]` | software renderer: stage, costumes, effects, pen canvas, overlays |
| `host_render_bubble.c` | Scratch 3.0 say/think bubbles (`TextBubbleSkin` geometry, wrapping, tails) |
| `host_render_monitor.c` | on-stage variable, list and built-in reporter monitors |
| `host_render_ui.c` | ask/answer input box |
| `host_render_draw.c` | anti-aliased rounded rect, circle, triangle and thick line primitives |
| `host_gdi.[ch]` | Windows GDI text measurement and rasterisation shared by the overlays |
| `host_gdi_ttf.c` | Linux text measurement and rasterisation via stb_truetype over Liberation/DejaVu fonts |
| `host_chrome.[ch]` | window toolbar and pause/play button (chrome outside the stage) |
| `host_win32.[ch]` | Windows window, presentation, input, fixed-step clock |
| `host_x11.[ch]` | Linux X11 window, presentation, input, fixed-step clock |
| `host_posix.[ch]` | Linux filesystem, process, tmp and crash helpers |
| `host_ui.[ch]` | debug overlay, target inspector, thread list, help |
| `host_keymap.[ch]` | project key scan, conflict-aware debug toggle, modal input routing |
| `host_main.c` | CLI: `run`, `render`, `build`, `version` |
| `host_crash.[ch]` | crash report state, exception filter, stack/symbol dump, crash log path |
| `host_trace_source.[ch]` | live/trace/memory frame sources, rewind, line readers |
| `host_run.h`, `host_run_common.c` | run options, key-plan helpers, `parse_int`, `write_png`, startup marks |
| `host_run_offscreen.c` | offscreen renderer loop (`run_offscreen`) |
| `host_run_window.c` | windowed player (`run_window`), chrome composition and sound dispatch |
| `host_pack.[ch]` | embeds a project into a single executable (`.exe` on Windows, ELF on Linux) |
| `tools/ref-capture` | Node + headless Chromium reference frames from scratch-vm |
| `tools/s2l-verify` | C comparator: per-frame pixel metrics and gates |
| `tests/` | C test programs for image, audio, zip, project, renderer |

## Build

On Windows, from the repository root with a MinGW toolchain on `PATH` (shell
is git-bash; native tools need Windows paths, so wrap MSYS paths with
`cygpath -m`):

```sh
cmake -S src/host -B build/host -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build/host
```

On Windows the default build is static (`-static`), so `scratchhost.exe` has
no runtime DLL dependencies.

On Linux the host uses X11 for the window, presentation and input, ALSA for
sound, stb_truetype over the system's Liberation fonts for text (set
`S2L_FONT_DIR` to override the font directory) and the CPU renderer
(`--renderer gpu` falls back to it). It needs a C11 compiler, CMake 3.20+,
Ninja or Make, `make` for the vendored LuaJIT, and the libX11, libXext and
alsa-lib development headers and libraries (for example `libx11-dev`,
`libxext-dev` and `libasound2-dev` on Debian/Ubuntu, or `libX11-devel`,
`libXext-devel` and `alsa-lib-devel` on Fedora/Bazzite). The windowed tests
and `tests/host_ui_gate.mjs` need an X display; on a headless runner run them
under `xvfb-run -a`. Build and run the tests with:

```sh
cmake -S src/host -B build/host -G Ninja -DCMAKE_BUILD_TYPE=Release -DS2L_ENGINE_BACKEND=luajit
cmake --build build/host -j 2
ctest --test-dir build/host
```

The `image` and `audio` ctests decode the decompiled reference projects in
`$TEMP/out_2048`, `$TEMP/out_mast3` and `$TEMP/out_physics` (`/tmp/out_*` when
`TEMP`/`TMP` is unset); decompile game2048, mast3d and physics there first, as
the CI host jobs do.

`scratchhost build <project-dir> -o Game` produces a standalone Linux ELF that
embeds the project and stdlib and runs with no arguments (it extracts its
payload to a cache directory under `$TMPDIR` on first launch). The same
binaries and packaged games can be wrapped as AppImages with
`tools/build-appimage.sh` (needs a type-2 AppImage runtime in
`S2L_APPIMAGE_RUNTIME` and `mksquashfs`):

```sh
tools/build-appimage.sh game ~/Desktop/mast3d ~/Desktop/AppImages/mast3d.AppImage --name mast3d
tools/build-appimage.sh host build/host/scratchhost ~/Desktop/AppImages/scratchhost.AppImage --name scratchhost
tools/build-appimage.sh s2l bin/s2l ~/Desktop/AppImages/s2l.AppImage --name s2l
```

The engine backend defaults to LuaJIT on native x86_64 (built from
`c/vendor/luajit` with make), falling back to stock Lua 5.4 (`lua54`) and then
the custom C interpreter (`slc`). Override with
`-DS2L_ENGINE_BACKEND=luajit|lua54|slc`.

## Usage

```sh
scratchhost run <project.sb3|dir> [--trace FILE] [--frames N] [--window|--no-window]
scratchhost render <project.sb3|dir> --frames N [--start-at F] --out DIR
scratchhost build <project.sb3> -o Game        # Game.exe on Windows, ELF on Linux
```

Stage UI flags for `run` (window, hidden window and offscreen):

| Flag | Effect |
|---|---|
| `--answer TEXT` | answer the first pending ask once, on the step after the question appears |
| `--answers FRAME:TEXT,...` | answer the ask on the step that produces `FRAME` (commas split entries, the first colon splits frame from text) |
| `--ask-text TEXT` | pre-fill the ask input box (the typed text is drawn in the box) |
| `--paused` | start paused (window mode) |
| `--pause-at FRAME` | pause when `FRAME` is reached (window mode) |

## Stage UI

The renderer draws Scratch 3.0's on-stage UI over the composited stage, in the
same order as scratch-gui: say/think bubbles, monitors and the ask input box.
The frame payload carries the monitor snapshots (`monitors`), the pending ask
prompt (`question`) and whether the prompt is shown in the asking sprite's
bubble (`question_in_bubble`); the engine fills them from the runtime snapshot
and the trace formats (JSON and binary v2) store them, so replay and live play
draw the same pixels. The pause/play control is window chrome, never part of
the stage raster: offscreen frames and stage screenshots never contain it.

- **Monitors** — variables, lists and built-in reporters (`x position`,
  `y position`, `direction`, `size`, `costume number/name`, `backdrop
  number/name`, `volume`, `tempo`, `answer`, `loudness`, `username`, `timer`,
  `current *`) in `default`, `large`, `slider` and `list` modes, with
  scratch-gui's colours, labels (`Sprite: label` for sprite-local monitors),
  list rows/footer and auto-placement when `x`/`y` are null. `show variable`,
  `hide variable`, `show list` and `hide list` create or hide monitors at run
  time.
- **Bubbles** — `say` and `think` bubbles use scratch-render's
  `TextBubbleSkin` geometry: 170px max line width, 50px minimum width, 4px
  stroke, 10px padding, 16px corner radius, 12px tail, 14px Helvetica-family
  text on 16px lines, `#575E75` text, white fill and a 15% black stroke.
- **Ask input** — while a question is pending, the ask box sits at the bottom
  of the stage with the Scratch question container, focused pill input, caret
  and purple submit button. The prompt is drawn as the box label only when the
  asking target is hidden or is the stage; a visible sprite shows it in its
  say bubble, matching scratch-vm's `_askNextQuestion`. In a window, typing,
  Backspace and Enter go to the ask box while a question is pending and the
  project receives no keys or clicks; clicking the submit button answers too.
- **Window chrome** — window mode adds a 40px dark toolbar strip above the
  stage (spanning the full client width, including above the debug panel).
  A 32x32 white pause/play button sits at the right end of the stage area in
  that toolbar, with orange pause bars while running or a play triangle while
  paused. Clicking it or pressing `Alt+X` toggles pause (the debug layer's
  `Space` still works); pausing stops audio and freezes the simulation while
  the renderer keeps presenting the frozen frame. Clicks in the toolbar are
  consumed and never reach the stage or the project. The stage raster itself
  is identical whether paused or not, and offscreen rendering never draws the
  toolbar.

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
