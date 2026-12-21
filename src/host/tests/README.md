# Host tests

## test_image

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
