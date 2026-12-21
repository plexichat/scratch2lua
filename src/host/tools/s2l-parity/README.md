# s2l-parity — renderer parity harness

Renders the same frames through the CPU reference renderer and the D3D11
backend and compares the buffers directly, with no PNG round trip. One row per
scale: mean absolute error, share of pixels over the tolerance, worst channel
difference, share of exactly identical pixels, and the coverage delta the
comparator's `coverage-agreement` gate uses. Exit code 0 only when every scale
passes.

This is the fast check for "did the GPU backend drift from the reference".
`s2l-verify` remains the gate against scratch-vm reference frames; this tool
compares our two backends against each other.

## Build

Built by the host CMake project as `s2l-parity` when
`tools/s2l-parity/parity_main.c` exists.

## CLI

```
s2l-parity --project <project.sb3|dir> --trace TRACE.jsonl [--frames N]
           [--scales 1,2] [--tol 32] [--mae-max 12] [--tol-share-max 0.10]
           [--coverage-exempt-max 0.05] [--json OUT.json]
```

Defaults: 30 frames, scale 1, `--tol 32`, `--mae-max 12`,
`--tol-share-max 0.10` — the same numbers `s2l-verify compare` uses.

## Gates

A scale passes when mean `mae <= --mae-max`, mean `pct_over_tol <=
--tol-share-max`, and mean coverage delta `<= --coverage-exempt-max`.

## The coverage exemption

The coverage gate compares the share of pixels at the image's modal colour. A
±1–2 shift moves that modal colour on a noisy image, so the gate is strict by
default (0.05) and can be raised per run with `--coverage-exempt-max`. A row
that passes only because of the raised bound prints `PASS*` and the tool prints
the reason under the table, so the exemption is always visible in the output.

The one project that needs it is mast3d, at 0.30. The hardware quantises the
blend's source alpha to 8 bits, so a 0.7 pen op blends with 178/255 = 0.69804
instead of 0.7; over the whole-stage fog dot that shifts the destination term
by 0.35 levels, enough to cross the rounding boundary on half the pixels. The
agreement gate (`mae`, `pct_over_tol`) passes by 37× on the same frames, and
the CPU path is unaffected — this is a property of fixed-function blending, not
a renderer bug. See `reports/SCRA-6.md` for the measurement.

## Example

```sh
for p in blank game2048 physics mast3d; do
  build/host/s2l-parity.exe \
    --project ~/.capy/work/ref/real/$p.sb3 \
    --trace ~/.capy/work/ref/capture/$p/trace.jsonl \
    --frames 10 --scales 1,2
done
```
