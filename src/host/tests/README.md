# Host tests

Each test is a standalone C program linked against the host sources; there is
no test framework. Exit status is 0 when every check passed. `ctest` builds and
runs all of them on Linux and Windows (see `src/host/README.md`); the
standalone build commands below are the Windows/MSYS2 equivalents. The asset
tests read decompiled reference projects from `$TEMP/out_2048`,
`$TEMP/out_mast3` and `$TEMP/out_physics` (on Linux `/tmp/out_*` when
`TEMP`/`TMP` is unset); CI decompiles the provisioned core projects there
before running ctest.

## Audio (`test_audio`)

`test_audio` decodes every `.wav`/`.mp3` in the given asset directories,
cross-checks durations against the `project.lua` beside them, renders a
headless three-voice mix to `~/.capy/work/audiotest/mix.wav`, and exercises
the mixer rules (silence, `stop_all`, `stop_voice`, looping and one-shot
voices, saturating sums, concurrent play/stop, keyed retrigger where one key
restarts its voice and different keys run concurrently). With no `--dir` it
reads `$TEMP/out_mast3/assets` and `$TEMP/out_2048/assets` (`/tmp` on Linux
when `TEMP`/`TMP` is unset).

Build and run from the repository root. The shell is git-bash and the
compiler is native Windows, so wrap paths in `cygpath -m`:

```sh
mkdir -p /tmp/host-tests
gcc -std=c11 -O2 -Wall -Wextra -static \
    -I"$(cygpath -m src/host)" -I"$(cygpath -m src/host/vendor)" \
    src/host/host_audio.c src/host/tests/test_audio.c \
    -o "$(cygpath -m /tmp/host-tests/test_audio.exe)" -lwinmm -lm
/tmp/host-tests/test_audio.exe \
    --dir "$(cygpath -m /tmp/out_mast3/assets)" \
    --dir "$(cygpath -m /tmp/out_2048/assets)"
```

`--device` additionally opens a WinMM `waveOut` device and plays a 300 ms
440 Hz tone. It reports whether the device opened and whether the device
thread mixed past the clip end, but an unavailable device is reported
rather than counted as a failure, so the test still passes on a headless
session.

`minimp3` is compiled into `host_audio.c` (`MINIMP3_IMPLEMENTATION` there
only); the test adds `-lwinmm` for the device path and `-lm` for the math
helpers.

## Image (`test_image`)

`test_image` walks `<project>/assets` for each reference project, decodes every
image asset, prints per-extension counts/bytes/throughput, dumps sample PNGs and
cross-checks SVG logical sizes against `project.lua`.

Build (git-bash; native gcc needs Windows paths, hence `cygpath -m`):

```sh
mkdir -p build/host-tests
gcc -std=c11 -O2 -static -I"$(cygpath -m src/host)" -I"$(cygpath -m src/host/vendor)" \
  src/host/host_image.c src/host/tests/test_image.c \
  -o "$(cygpath -m build/host-tests)/test_image.exe" -lm
```

Run (defaults: `$TEMP/out_2048`, `$TEMP/out_mast3`, `$TEMP/out_physics`, or
`/tmp/out_*` on Linux when `TEMP`/`TMP` is unset; dumps go to
`%USERPROFILE%/.capy/work/imgdump` or `$HOME/.capy/work/imgdump`):

```sh
"$(cygpath -m build/host-tests)/test_image.exe"
```

With explicit project directories:

```sh
"$(cygpath -m build/host-tests)/test_image.exe" "$(cygpath -m /tmp/out_2048)" \
  "$(cygpath -m /tmp/out_mast3)" "$(cygpath -m /tmp/out_physics)"
```

Options: `-n N` images dumped per project (default 12), `-s S` SVG scale
(default 1.0), `-d DIR` dump root. Exit status 0 means every asset decoded and
every gate passed.

## Input (`test_input`)

`test_input <fixture-dir>` is the ctest test for the input path. It proves
window messages become `host_window_events`, a fed `s2l_input` reaches a
running script (`scratch.key_pressed("space")`, `scratch.mouse_down()`), held
keys format into the engine key list, and the mouse model reports position and
button state. It uses a hidden window only; nothing appears on screen. Exit
status is 0 when every check passed, 1 on failure, 2 on bad usage.

The same binary is a message injector for a running host:

```sh
test_input inject key <vk> [--pid N]
test_input inject mouse <x> <y> [down] [--pid N]
```

It finds the host's top-level window of class `Scratch2LuaHostWindow` (hidden
windows included), retrying for up to five seconds to race a launch. `--pid N`
restricts the match to that process. Exit status is 0 when the messages were
posted, 1 when no matching window appeared, 2 on bad usage.

## Packaged exe input gate (`tests/exe_input_gate.mjs`)

Run after building the host (`cmake --build build/host`):

```sh
node tests/exe_input_gate.mjs \
    --host build/host/scratchhost.exe \
    --injector build/host/test_input.exe \
    --out build/exe-input
```

On Linux the binaries have no `.exe` suffix and the windowed launches need an
X display, so run the gate under `xvfb-run -a`:

```sh
xvfb-run -a -s "-screen 0 1280x1024x24" node tests/exe_input_gate.mjs \
    --host build/host/scratchhost \
    --injector build/host/test_input \
    --out build/exe-input
```

Options: `--host`, `--injector` and `--out` override the defaults shown above;
`--keep` keeps the working directory and its logs. The gate copies
`src/host/tests/input_gate` and the repository `stdlib/` into a fresh project
directory, packs it with `scratchhost build`, and runs three headless launches
of the packed exe with `--hidden --no-overlay --renderer cpu --log FILE`:

- control: no injection for one second; the exe must still be running and must
  not print `SEEN-`.
- keyboard: `test_input inject key 32`; the exe must exit nonzero and report
  `SEEN-KEY` on stderr or in its log.
- mouse: `test_input inject mouse 240 180 down`; the exe must exit nonzero and
  report `SEEN-MOUSE` on stderr or in its log.

The hidden window never appears on the desktop. Any exe still alive at a
timeout or in the cleanup path is killed with its process tree. Exit status is
0 only when all three cases pass, 1 when setup or any case fails, 2 on bad
usage.
