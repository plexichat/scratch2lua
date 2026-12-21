# Visual parity measurements

Per-region measurements of the C host against a real TurboWarp capture, for the
geometry and colour questions a single MAE cannot answer: tile fill colours,
corner radii, edge antialiasing, sprite scale, pen stroke width and centring,
and the stage background.

## Running

```sh
cd bench/turbowarp && npm install          # once, for pngjs
node bench/visual/measure.js <command> --tw <out>/tw --host <out>/host [...]
```

| command | what it reports |
|---|---|
| `align` | per-frame MAE, max, over-tolerance share, difference bbox, aligned/misaligned |
| `offset` | best (TurboWarp frame, host frame) pairs, to tell a phase shift from a different state |
| `bg` | stage background colour at the four corners and the whole-frame modal colour |
| `tiles` | per-costume fill colour, corner radius, edge profile, edge sharpness, measured vs expected size |
| `filter` | scores nearest-neighbour and bilinear resampling of the source costume against each side |
| `pen` | per-stroke width and centroid, against the trace's pen geometry |
| `crop` | writes an enlarged region of one or both captures, for eyeballing |

`tiles` and `pen` need `--project <sb3> --trace <trace.jsonl>`; the rest only
need the two capture directories.

## How the numbers are derived

The central primitive is *coverage*: when a shape of known colour `fg` is drawn
over a known background `bg`, the rendered pixel is `fg*a + bg*(1-a)`, so `a`
can be recovered by projecting the pixel onto `fg-bg`. That is what
antialiasing, corner radii and stroke widths are made of, and it works the same
way for a GPU and a software rasteriser.

Expected geometry comes from the source assets, not from assumptions: a
costume's visible shape is recovered from its alpha channel when it has one, or
by projecting onto the fill colour when the costume is opaque with the stage
colour baked into its padding (as the 2048 tiles are). Corner radii are fitted
by least squares to the quarter-circle boundary at 0.01 px resolution.

## The probe project

`probe/build.js` generates `probe.sb3`: a static project that draws known
geometry on frame 0 and then stops, so both renderers are looking at the same
scene on every frame no matter how their simulations are timed.

- three solid 100x100 bitmaps at size 100, 50 and 200, for scale accuracy;
- pen strokes of size 1, 2 and 3 at whole-pixel, half-pixel and quarter-pixel
  positions, for stroke width and centring.

```sh
node bench/visual/probe/build.js
node src/host/tools/ref-capture/capture.mjs --project bench/visual/probe/probe.sb3 \
    --frames 3 --out <dir> --fps 30
./build/host/scratchhost.exe render bench/visual/probe/probe.sb3 \
    --trace <dir>/trace.jsonl --frames 3 --scale 1 --out <dir>/host --quiet
cd bench/turbowarp && node capture.js <probe.sb3> <dir> --frames 0,1,2
```

## Reading the output

`aligned` is a cheap gate: a frame whose difference bbox covers the whole stage
*and* whose over-tolerance share is large is a different simulation state, not a
rendering difference. Report those separately. `offset` proves whether the two
runs are merely phase-shifted.
