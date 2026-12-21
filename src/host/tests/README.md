# Host tests

Each test is a standalone C program linked against the host sources; there is
no test framework. Exit status is 0 when every check passed.

## Audio (`test_audio`)

`test_audio` decodes every `.wav`/`.mp3` in the given asset directories,
cross-checks durations against the `project.lua` beside them, renders a
headless three-voice mix to `~/.capy/work/audiotest/mix.wav`, and exercises
the mixer rules (silence, `stop_all`, `stop_voice`, looping and one-shot
voices, saturating sums, concurrent play/stop, keyed retrigger where one key
restarts its voice and different keys run concurrently). With no `--dir` it
reads `%TEMP%/out_mast3/assets` and `%TEMP%/out_2048/assets`.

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

Run (defaults: `%TEMP%/out_2048`, `%TEMP%/out_mast3`, `%TEMP%/out_physics`;
dumps go to `%USERPROFILE%/.capy/work/imgdump`):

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
