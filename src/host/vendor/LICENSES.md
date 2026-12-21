# Vendored single-header dependencies

All sources here are unmodified upstream files, vendored so the host builds and
runs with no network access. Only single-file libraries are vendored.

| File | Upstream | Version / commit | Licence |
|---|---|---|---|
| `stb_image.h` | https://github.com/nothings/stb | master @ 2026-12 | Public domain (Unlicense) or MIT — see file header |
| `stb_image_write.h` | https://github.com/nothings/stb | master @ 2026-12 | Public domain (Unlicense) or MIT — see file header |
| `nanosvg.h` | https://github.com/memononen/nanosvg | master @ 2026-12 | zlib licence — see file header |
| `nanosvgrast.h` | https://github.com/memononen/nanosvg | master @ 2026-12 | zlib licence — see file header |
| `miniz.h`, `miniz.c` | https://github.com/richgel999/miniz | master @ 2026-12 | MIT — see file header |
| `jsmn.h` | https://github.com/zserge/jsmn | master @ 2026-12 | MIT — see file header |
| `minimp3.h`, `minimp3_ex.h` | https://github.com/lieff/minimp3 | master @ 2026-12 | CC0-1.0 (public domain dedication) — see file header |

`miniz` upstream ships as a single implementation file plus its declaration
header; `minimp3` upstream ships as `minimp3.h` and the optional `minimp3_ex.h`
decoder wrapper. Those are the only two-file libraries; everything else is a
single header.

Nothing here is patched. Behaviour differences we depend on live in our own
code under `src/host/`.
