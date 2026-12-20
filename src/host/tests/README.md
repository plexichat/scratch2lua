# Host tests

Each test is a standalone C program linked against the host sources; there is
no test framework. Exit status is 0 when every check passed.

## Audio (`test_audio`)

`test_audio` decodes every `.wav`/`.mp3` in the given asset directories,
cross-checks durations against the `project.lua` beside them, renders a
headless three-voice mix to `~/.capy/work/audiotest/mix.wav`, and exercises
the mixer rules (silence, `stop_all`, `stop_voice`, looping and one-shot
voices, saturating sums, concurrent play/stop). With no `--dir` it reads
`%TEMP%/out_mast3/assets` and `%TEMP%/out_2048/assets`.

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
