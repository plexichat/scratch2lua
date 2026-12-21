# Visual and typography measurement

Per-region measurement of the C host against real TurboWarp. Nothing here
touches the renderer; every number comes from two PNGs of the same frame.

## Tools

| file | what it does |
|---|---|
| `textmetrics.js` | coverage maps, ink mass, stroke runs, glyph advances, best-shift alignment, IoU |
| `measure.js` | the project regions: 2048's four digit tiles and Mast 3D's welcome and label text |
| `sweep.js` | builds a scriptless `.sb3` + trace: ten font sizes, every Scratch font family, a `scale()` transform, a transparent costume, and the real 2048/Mast 3D SVG text assets |
| `sweep-measure.js` | measures the sweep regions |
| `diff.js` | whole-frame MAE, over-tolerance share, difference bbox, optional heatmaps |
| `align.js` | frame alignment helper |

## Capturing

Both sides must render the same state. The host replays a trace; TurboWarp is
driven from the same trace by `bench/turbowarp/capture.js`:

```sh
cd bench/turbowarp
node capture.js <project.sb3> <out-dir> --trace <capture>/trace.jsonl --frames 0,1,...,30
cd ../..
./build/host/scratchhost.exe render <project.sb3> --trace <capture>/trace.jsonl \
    --frames 31 --scale 1 --renderer cpu --out <out-dir>/host --quiet
```

## Measuring

```sh
cd bench/visual
node measure.js <out-dir> --project 2048
node measure.js <out-dir> --project mast3d
node diff.js <out-dir>/tw <out-dir>/host --frames 31
```

The typography sweep is generated and captured the same way:

```sh
node sweep.js <sweep-dir>            # writes sweep.sb3, trace.jsonl, regions.json
node ../turbowarp/capture.js <sweep-dir>/sweep.sb3 <sweep-dir> \
    --trace <sweep-dir>/trace.jsonl --frames 0,1,2,3,4
./build/host/scratchhost.exe render <sweep-dir>/sweep.sb3 \
    --trace <sweep-dir>/trace.jsonl --frames 5 --scale 1 --renderer cpu \
    --out <sweep-dir>/host --quiet
node sweep-measure.js <sweep-dir>
```

`SWEEP_RAW` takes a semicolon-separated list of real project SVGs to add to
frame 4, e.g. 2048's `Restart` button and Mast 3D's `dev=1` document label.

## Reading the numbers

- **mass** is the sum of per-pixel coverage, so it is independent of the
  background and the text colour. A mass ratio below 1 means the host's text is
  lighter.
- **partial** is the share of ink mass in partially covered pixels. GDI hinting
  lowers it at small sizes (stems snap to whole pixels); a soft upscale raises
  it.
- **runs H/V** are mean horizontal and vertical ink run lengths: a direct
  stroke-width proxy.
- **shift** is the integer translation of the host image that best matches
  TurboWarp; **IoU** is measured after that shift, so shape and position are
  separated.
