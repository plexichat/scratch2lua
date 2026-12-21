# Visual parity bench

Pixel comparison of the C host against a real TurboWarp build, frame by frame.

Both sides replay the same `trace.jsonl`, so a pixel difference is a renderer
difference and nothing else. `bench/turbowarp/capture.js` forces each frame's
recorded target state into the TurboWarp VM and replays the recorded pen ops
through the pen extension's own blocks; `scratchhost render --trace` does the
same thing in C.

## Install

```sh
cd bench/visual && npm install
```

## Capture both sides

```sh
cd bench/turbowarp
node capture.js <project.sb3> <out> --trace <capture>/trace.jsonl --frames 0,1,...,30
cd ../..
./build/host/scratchhost.exe render <project.sb3> --trace <capture>/trace.jsonl \
    --frames 31 --scale 1 --renderer cpu --out <out>/host --quiet
```

Pass `--renderer cpu` explicitly. The default is the D3D11 backend, and the two
backends do not agree with each other, so an unqualified run measures whichever
one the build happened to pick.

## Compare

```sh
node bench/visual/diff.js <out>/tw <out>/host --frames 31 --table
```

Per frame it reports MAE over R,G,B, the share of pixels over the tolerance, and
the bounding box of those pixels. With `--region name:x,y,w,h` it adds, per
region, the MAE, the over-tolerance share, the ink count on each side, the ink
centroid shift and the mean signed channel bias.

Read the region numbers like this:

- **ink ratio** near 1 with a **centroid shift** near 0 means the stroke is in
  the right place at the right weight; a ratio away from 1 with a shift near 0
  means the stroke is the wrong width or the wrong edge profile.
- **centroid shift** away from 0 means the stroke is drawn off by that many
  pixels, which is a snap or projection problem.
- **bias** is the signed mean per channel: a uniform bias is a colour or alpha
  error, a bias that changes sign across a region is an edge-profile error.

`--heatmap DIR` writes an amplified difference image per frame, `--crop
name:x,y,w,h --crop-frame N --crop-out DIR --crop-scale S` writes a zoomed crop
of both sides, and `--json FILE` writes the same numbers as JSON.

## Decomposing a frame

A whole-frame MAE mixes every layer. To attribute a difference, replay a
filtered copy of one trace line and compare that:

```sh
node -e 'const fs=require("fs");const f=JSON.parse(fs.readFileSync("trace.jsonl","utf8").split("\n")[1]);
f.pen=f.pen.filter(o=>o.op!=="stamp");fs.writeFileSync("pen-only.jsonl",JSON.stringify(f)+"\n")'
```

Capture and render `pen-only.jsonl` on both sides, then diff. The same trick
with `o.op==="stamp"` isolates the costume and SVG rasteriser from the pen
rasteriser. On Mast 3D that split puts every over-tolerance pixel in the SVG
stamp and leaves the pen layer at 0.00% over tolerance.

## Caveats

- A trace over 2 GiB replays as zero frames: `trace_source_open` reads the file
  size into a 32-bit `long`, so `ftell` overflows and the reader starts at EOF.
  Truncate the trace to the frames under test.
- Frames where the two sides are in different simulation states are not
  rendering evidence. `align.js` cross-compares every reference frame with every
  captured frame to expose a phase difference; with trace replay there should be
  none.
