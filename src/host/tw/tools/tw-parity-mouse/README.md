# tw-parity-mouse — the pointer-lock fixture for `test_mouse.c`

Records what TurboWarp's real pointer-lock addon reports for `mouse x`,
`mouse y` and `mousedown`, so the C model in `src/host/tw/tw_mouse.c` is
checked against the implementation rather than against a transcription of it.

The harness loads:

- `tw-scratch-vm/src/virtual-machine.js` (the real VM, CommonJS, no browser);
- `tw-packager/src/addons/pointerlock.js` (the real addon, byte for byte);
- a stub `scaffolding`: a fake canvas with `requestPointerLock` and
  `contains`, a `layersRect` of 480x360, an `addEventListener` that records
  `PROJECT_RUN_START`, and a Node `EventTarget` standing in for `document`.

It dispatches a scripted sequence of `mousemove`/`mousedown`/`mouseup` events
with `movementX`/`movementY`/`button`, calls `vm.runtime._step()` once per
frame, and records the values a project would see before each step.

## Requirements

- Node 20+ (tested on 24.12).
- A TurboWarp reference checkout at `~/.capy/work/ref` containing
  `tw-scratch-vm/` and `tw-packager/`, or `TW_REF_ROOT` pointing at it.

No `npm install` is needed: the harness uses Node built-ins only.

## Usage

```sh
node src/host/tw/tools/tw-parity-mouse/capture.mjs
node src/host/tw/tools/tw-parity-mouse/capture.mjs --out /tmp/fixture.json
```

The default output is `fixture.json` next to the script. It is committed, so
`test_mouse.c` runs without Node:

```sh
cmake --build build/host
cd build/host && ./test_mouse.exe
```

`test_mouse.exe` finds the fixture through `__FILE__` (the source path CMake
compiled it with), then falls back to `src/host/tw/tools/tw-parity-mouse/fixture.json`
relative to the working directory. Pass a path as the first argument to
override.

## Output

```json
{
  "vm_version": "2.1.46",
  "packager_version": "3.14.0",
  "addon_sha256": "…",
  "stage_width": 480,
  "stage_height": 360,
  "variants": [
    {
      "misc_limits": false,
      "frames": [
        {
          "events": [{"type": "move", "dx": 25, "dy": 0}],
          "client_x": 265, "client_y": 180,
          "x": 25, "y": 0, "down": 0,
          "tw_x": 25, "tw_y": 0
        }
      ]
    }
  ],
  "unlocked": [
    {
      "misc_limits": false,
      "samples": [{"x": 0, "y": 0, "scratch_x": -240, "scratch_y": 180}]
    }
  ]
}
```

- `x`, `y`, `down` — what the project would see with the correct
  `stageHeight` Y scale. This is what `tw_mouse` must produce.
- `tw_x`, `tw_y` — what the real addon actually produces, bug included.
- `client_x`, `client_y` — the addon's stored client position after the
  frame's events, so the test can check the model's internal position too.
- `unlocked` — `scratch-vm/src/io/mouse.js` `postData` values for the
  unlocked path, recorded from a VM with no addon so the addon's per-step
  recentre cannot wipe them.

Both rounding modes are recorded: `misc_limits: false` is three decimals,
`misc_limits: true` is integer, matching `Mouse.getScratchX/Y`.

## The `stageWidth` Y bug

`pointerlock.js` computes

```js
mouse._scratchY = mouse.runtime.stageWidth * ((y / height) - 0.5);
```

where `stageHeight` belongs. On the default 480x360 stage a 10 px upward move
reports `-13.333` instead of `-10`, and a 250 px move reports `-333.333`
instead of `-250`. `tw_mouse` uses `stageHeight`; the fixture carries both
numbers and `test_mouse.c` asserts they differ wherever the bug is visible.

The script also covers pure horizontal and vertical movement, diagonals,
movement past every stage edge (no clamping while locked), multiple events in
one frame, button down/up across frames including the right button, fractional
movement, and the recentre after each step (a repeated movement produces the
same value because every frame starts from the centre).

## Notes

- The addon is loaded through a `data:` URL because the packager's
  `package.json` is CommonJS and the addon is an ES module (`export default`).
  The bytes are the checkout's; only the module wrapper differs.
- The VM prints `Central dispatch replacing existing service provider` when a
  second VM is created. It is a scratch-vm singleton warning and does not
  affect the per-runtime mouse device; the values are deterministic.
- The fixture is reproducible: running the harness twice produces identical
  bytes. Regenerate it only when the reference checkout changes, and commit
  the result with the code change that needs it.
