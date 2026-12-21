# Visual diff against real TurboWarp

Measures how the C host's software rasteriser differs from a real TurboWarp
build, frame by frame, on the same simulation state.

`bench/turbowarp/capture.js` produces the TurboWarp side: it packs the project
with `@turbowarp/packager`, loads it in headless Chromium with a virtual clock
and the SPEC 4 LCG, and steps the VM by hand so frame N is the same simulation
state the C host replays from its trace. Check `meta.json`'s `webgl` line says a
real GPU — a SwiftShader run is software-rendered and its edges are not the
reference.

## Install

```sh
cd bench/visual
npm install
```

## Capture both sides

```sh
cd bench/turbowarp
node capture.js <project.sb3> <out> --frames 0,1,2,...,59

cd ../..
./build/host/scratchhost.exe render <project.sb3> \
    --trace <capture>/trace.jsonl --frames 60 --scale 1 --out <out>/host --quiet
```

## Measure

```sh
node analyze.js --ref <out>/tw --got <out>/host --frames 60 --json report.json --md report.md
```

`analyze.js` reports, per frame:

- global MAE, share of pixels over tolerance, and the difference bbox, plus an
  **alignment verdict**. A frame whose difference covers the stage with a large
  over-tolerance share is a simulation-phase difference, not a rendering
  defect, and is excluded from the fidelity numbers.
- the stage background colour, sampled where no sprite covers it;
- every sprite-sized connected component: sub-pixel bbox, size, centroid, modal
  fill colour, corner radius fitted to the sub-pixel outline, and the coverage
  profile across each straight edge;
- the glyph inside each tile as a coverage field: ink area, bbox, centroid, and
  the L1 difference against the reference.

Geometry is only summarised over **settled** frames — frames where the
reference scene's tile outlines are unchanged from the previous frame. A scale
animation that is one frame out of phase changes the tile size itself, so those
frames cannot say anything about the rasteriser.

## Attribute a difference to a filter

```sh
node resample.js --project <unpacked-sb3> --trace <capture>/trace.jsonl \
    --frame 35 --ref <out>/tw/frame_0035.png --got <out>/host/frame_0035.png \
    --costume 2
```

`resample.js` reproduces the host's costume blit exactly (`draw_target` +
`draw_bitmap_axis` in `src/host/host_render.c`), checks that reproduction
against the host frame, then re-renders the same costume with alternative
filters and sub-pixel offsets and scores each against the TurboWarp frame.
Whichever variant scores lowest names the cause. On `game2048` the answer is
`nearest`: TurboWarp matches a nearest-neighbour sample to MAE 0.002-0.018,
while the host's 2x2 bilinear scores 0.29-0.41 and an area-average box filter
0.72-3.13.

## Crops

```sh
node crop.js --ref <out>/tw/frame_0035.png --got <out>/host/frame_0035.png \
    --x 140 --y 96 --w 56 --h 56 --scale 8 --gain 4 --out digit2.png
```

Writes `reference | host | amplified diff` side by side, so a difference that is
invisible at 1:1 becomes legible without moving it.
