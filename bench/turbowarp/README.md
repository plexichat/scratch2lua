# TurboWarp reference benchmark

TurboWarp is the performance reference for this project. It compiles Scratch
blocks to JavaScript, so it is a much harder target than scratch-vm and a much
more honest one. This directory packs a project into a standalone TurboWarp HTML
and times it in Chromium on the same machine as the C runtime, so the two
numbers are directly comparable.

## Install

```sh
cd bench/turbowarp
npm install
npx playwright install chromium
```

## Run

```sh
node pack.js  <project.sb3> <out.html>
node bench.js <out.html>
```

`pack.js` uses `@turbowarp/packager` to produce a self-contained HTML with the
TurboWarp VM compiled in. `bench.js` loads it in Chromium, wraps
`Runtime.prototype._step` and the renderer's `draw`, and reports the median and
mean of each over ~120 frames.

## Reading the output

```json
{
  "frames": 120,
  "step_ms_median": 0.4,
  "draw_ms_median": 0.1,
  "webgl": "ANGLE (NVIDIA, NVIDIA GeForce RTX 2070 SUPER ... Direct3D11)"
}
```

`step_ms` is the VM frame and `draw_ms` is the renderer, which map onto the C
harness's `engine_ms` and `render_ms`. **Check the `webgl` line**: if it says
SwiftShader the run is software-rendered and the draw number is meaningless.
The launcher passes `--use-angle=d3d11 --enable-gpu --ignore-gpu-blocklist` to
get a real GPU in headless Chromium.

Use the median, not the mean — the first frames after load are outliers.

## Measured on denex (Ryzen 5 5600X, RTX 2070 SUPER, D3D11)

| project | step ms | draw ms | C runtime frame | gap |
|---|---|---|---|---|
| blank | ~0 | ~0 | 0.39 ms | — |
| game2048 | 0.4 | 0.1 | 4.64 ms | 8.4x slower |
| physics | 1.2 | 0.1 | 26.70 ms | 20.5x slower |

The gap splits by owner: on 2048 the render is 36x slower because TurboWarp
draws on the GPU and we rasterise in software; on physics the engine is 21x
slower because TurboWarp compiles blocks to JS and we tree-walk Lua.

## Caveats

- These runs are not input-driven, so they compare the same idle window as the
  C harness's replay mode. A project that waits for input measures almost
  nothing in either.
- The packager writes a sandboxed iframe that Chromium blocks under `file://`;
  the VM still runs in the main frame and frames still advance, so the numbers
  are valid, but the console noise is expected.
