# Verification harness

This directory holds the differential verification harness for the
Scratch <-> Lua toolchain described in `docs/SPEC.md`. It has three moving
parts:

| Path | Purpose |
|---|---|
| `gen_fixtures.py` | Deterministic generator for the `.sb3` fixture corpus |
| `harness/run_sb3.js` | Headless scratch-vm reference runner and trace producer |
| `harness/compare_traces.py` | SPEC 4.1 trace comparator |
| `harness/run_lua.py` | Stock-Lua (or `slc`) trace runner wrapper |
| `test_harness.py` | Self-checks for the pieces above |

The generated `.sb3` files live in `fixtures/generated/` and are gitignored.
`fixtures/manifest.json` is committed metadata: it lists every scenario, its
frames/seed, the assets it uses and what it verifies.

## Requirements

* Python 3.11+ (standard library only for the generator/comparator).
* Node 20+ with `scratch-vm` 5.0.300 (and `jszip`) resolvable.
* Lua 5.4.  On the development device stock Lua lives at
  `~/.capy/work/ref/lua.exe`; elsewhere pass `--lua` or set `S2L_LUA`.

For the reference device setup:

```sh
export NODE_PATH="$HOME/.capy/work/ref/node_modules"
```

or install locally:

```sh
npm install --no-save scratch-vm@5.0.300 jszip@3.10.1
export NODE_PATH="$PWD/node_modules"
```

## Generate the fixtures

```sh
python tests/gen_fixtures.py
python tests/gen_fixtures.py --list
python tests/gen_fixtures.py --only motion_basics
```

The generator writes:

* `fixtures/generated/<name>.sb3`
* `fixtures/generated/<name>.manifest.json` (per-fixture manifest)
* `fixtures/generated/<name>.inputs.json` (only for scripted-input fixtures)
* `fixtures/generated/manifest.json` and `fixtures/manifest.json` (catalog)

ZIP timestamps are fixed and assets are addressed by MD5, so regenerating the
same tree is deterministic. The catalog records the SHA-256 of each canonical
`project.json` (not the compressed archive, whose zlib output can vary between
platforms).

## Run the reference

```sh
node tests/harness/run_sb3.js \
  tests/fixtures/generated/motion_basics.sb3 \
  --frames 4 --seed 12345 --trace /tmp/motion.jsonl
```

Options:

```
--frames N          number of frames to trace (default 30)
--trace FILE        write JSONL here (default stdout)
--seed S            initial LCG seed (default 0)
--fps 30|60         virtual frame rate (default 30)
--inputs FILE       scripted keys/mouse/answers/clicks
--summary FILE      final-state summary (default stderr, suppressed by --quiet)
--auto-answer TEXT  answer any pending ask-and-wait automatically
--loop-mode frame   one full thread pass per frame (default)
--loop-mode vm      native-ish 25 synthetic ms work budget per frame
--fields required   required target fields only (default)
--fields all        also emit volume/effects/say/pen_down
--vars FILTER       all (default), none, or comma-separated glob names
--lists FILTER      all (default), none, or comma-separated glob names
--quiet             suppress the summary
```

The trace is one compact JSON object per frame, matching SPEC 4.1. With
`--fields required` (the default for large-project acceptance runs) each
target contains exactly the required fields:

```
name clone x y direction size visible costume variables lists
```

and the top-level object contains `frame`, `targets`, `timer`, `answer`,
`mouse`, `clones`. `--fields all` additionally emits `volume`, `effects`,
`say`, `pen_down`; reference traces never emit pen geometry because there is no
renderer.

### Inputs

```json
{
  "keys": [{"frame": 2, "key": "space", "down": true}],
  "mouse": [{"frame": 3, "x": 10, "y": 20, "down": true}],
  "clicks": [{"frame": 5, "x": 0, "y": 0}],
  "answers": [{"frame": 6, "answer": "42"}]
}
```

If `--inputs` is omitted, `run_sb3.js` looks for
`<project>.inputs.json` next to the `.sb3`.

### Determinism model

* `Date.now()` is `frame * 1000/fps`, starting at 0. `runtime.currentMSecs`
  follows it, so wait/glide/timer timing is virtual.
* `Math.random()` is the SPEC 4 32-bit LCG
  (`state = (1664525*state + 1013904223) mod 2^32`, `unit = state / 2^32`).
  The shared stream is active only while a Scratch-visible random operation
  runs (`operator_random`, random go-to/point-towards, random list index).
  VM-internal `uid()` generation uses a separate deterministic stream so it
  cannot desynchronise the Scratch sequence.
* The sequencer is limited to one full thread pass per frame. A non-warp loop
  therefore executes one iteration per frame; a warp procedure runs its body
  in one pass up to the 500-tick warp budget.
* `setTimeout()` used by say-for-secs and simulated sound playback is a virtual
  queue drained at frame boundaries. Promises are drained with `setImmediate`
  between frames.
* Sound playback is simulated from `sampleCount / rate`, with a minimum of one
  frame; there is no audio output.
* Several scratch-vm 5.0.300 headless quirks are patched:
  * `RenderedTarget.setSize` is a no-op without a renderer; the runner applies
    the logical 1..1000 percentage clamp directly.
  * `RenderedTarget.getBounds` and touching-edge/point/sprite use the shared
    bounding-box approximation from costume `w`/`h` and rotation centre.
  * `switch backdrop to ... and wait` reads the shared `BlockUtility` after
    starting a backdrop hat; the runner captures the stack frame first.
  * Sound volume/effect blocks return an already-resolved promise in the VM,
    costing a frame; the runner drops that promise because SPEC 4 does not list
    them as yielding blocks.

The same fixture run twice produces byte-identical traces.

## Compare traces

```sh
python tests/harness/compare_traces.py a.jsonl b.jsonl
python tests/harness/compare_traces.py a.jsonl b.jsonl --tolerance 1e-6
python tests/harness/compare_traces.py a.jsonl b.jsonl --ignore 'targets[*].say'
python tests/harness/compare_traces.py a.jsonl b.jsonl --ignore-target-order
```

Policy:

* numbers compare with absolute tolerance (default `1e-6`);
* booleans and strings compare exactly, except that a numeric string and a
  number compare numerically (Scratch is dynamically typed). Use
  `--no-coerce-numbers` to make that strict;
* target snapshots are aligned by `(name, clone, occurrence)`; the required
  fields are `name clone x y direction size visible costume variables lists`;
* `volume`, `effects`, `say`, `pen_down` and top-level `pen`, `pen_count`,
  `pen_hash`, `timer`, `answer`, `mouse`, `clones` are optional and skipped
  when either producer omits them (SPEC 4.1);
* target sequence (layer order) is compared by default; `--ignore-target-order`
  disables that;
* `--ignore PATH` accepts dotted paths, `*` for one segment/index, and may omit
  the frame prefix (`targets[*].x` matches `$[0].targets[1].x`).

Exit status is 0 on equality, 1 on a mismatch, 2 on a usage/read error. The
first `--max-diffs` differences are printed as `path: left != right`.

## Run a Lua project

```sh
python tests/harness/run_lua.py path/to/project \
  --frames 30 --seed 123 --trace /tmp/lua.jsonl
```

The wrapper sets `S2L_FRAMES`, `S2L_TRACE=1` and `S2L_SEED`, runs
`lua main.lua` in the project directory, validates every non-empty stdout line
as a JSON object, and writes the trace. `--lua` overrides the default
`~/.capy/work/ref/lua.exe`. On failure it reports the interpreter's stderr;
timeouts are errors.

For fixtures with scripted inputs, pass the fixture manifest (or an inputs JSON
file):

```sh
python tests/harness/run_lua.py path/to/project \
  --manifest tests/fixtures/generated/sensing_mouse.manifest.json \
  --frames 8 --seed 12345 --trace /tmp/lua.jsonl
```

`run_lua.py` then synthesizes `inputs.lua` in the project directory. The table
is frame-indexed and matches the stdlib `options.inputs` contract:

```lua
return {
  [0] = { keys = {}, mouse_x = 0, mouse_y = 0, mouse_down = false },
  [2] = { keys = { "space" }, mouse_x = 10, mouse_y = 20,
          mouse_down = true, click = true },
  [3] = { keys = { "space" }, mouse_x = 10, mouse_y = 20,
          mouse_down = false },
}
```

Keys stay pressed until a matching up event, mouse coordinates/down state
persist, and a click is `true` for exactly one frame with `mouse_down=true`;
the next frame has `mouse_down=false`. The generated `main.lua` loads
`inputs.lua` and passes `opts.inputs = function(frame) return inputs[frame] end`.
The file is left in place for inspection; pass `--cleanup-inputs` to remove it.
The reference runner treats a scripted click the same way: mouse down on the
click frame and up on the following frame.

## Self-checks

```sh
python -m pytest tests/test_harness.py -q
```

The tests generate `motion_basics`, run the reference twice and assert
identical bytes, validate the required trace schema, exercise the comparator on
equal/different/ignored/optional-field traces, and run a fake Lua project
(valid JSON, interpreter error, non-JSON output). Node/scratch-vm and Lua tests
skip cleanly when the tools are absent.

## Fixture corpus

The generator currently produces 35 scenarios. The catalog covers:

* motion: goto/glide/point, edge bounce, setters and reporters;
* looks: costumes, size, effects, visibility, say/think and backdrop switches;
* sound: volume, effects and play-until-done timing;
* events: key hats, stage click, broadcasts and broadcast-and-wait;
* clones: clones of self and of another sprite, clone hats;
* control: repeat/repeat-until/wait-until/while/forever, stop this/other/all;
* custom blocks: numeric/boolean args, warp on/off, recursion;
* sensing: timer (reporter/reset/hat), mouse, keyboard, `sensing_of`;
* operators: arithmetic, comparisons, all mathops, seeded int/float random;
* variables and lists, including same-named local/global values;
* pen state and colour/size blocks;
* multiple sprites and layer order.

## Known limitations / spec gaps

* **Pen geometry is not traced by the reference.** Without a renderer the VM
  does not record line segments; `pen_down` is traced. Differential comparison
  skips `pen` when one side omits it.
* **Colour collision is not modelled.** `touching color` / `color is touching
  color` return false in the reference; bounding-box touching is modelled.
  Pixel-accurate collision is explicitly out of scope in SPEC 4.
* **Sprite click hats cannot be reached headlessly.** `mouse.postData` picks
  the stage when there is no renderer, so only stage-click hats fire; the
  `events_keys` fixture uses the stage click hat.
* **`control_for_each` is not covered by a differential fixture.** scratch-vm
  5.0.300 implements the Scratch 2 numeric `doForLoop` form, while SPEC 3.4
  describes list iteration (`for_each(var, list)`). The reference and spec
  disagree; this is reported as a gap rather than pinned into a fixture.
* **Wall-clock sensing blocks are not covered.** `sensing_current`,
  `days_since_2000`, `username` and `loudness` are not exercised; the virtual
  clock starts at 0 rather than a calendar epoch.
* **Hat start order** follows scratch-vm (front-most target first). Fixtures
  that could depend on cross-target start order are kept order-independent
  where practical; `events_broadcast` records the VM's scheduling order.
* The default `--fields required` trace omits optional target fields; use
  `--fields all` when validating `volume`/`effects`/`say`/`pen_down`.
* `run_lua.py` does not validate trace schema beyond "JSON object per line";
  use `compare_traces.py` or the Lua stdlib tests for schema checks.

## CI

`.github/workflows/ci.yml` runs:

* Python 3.11 with ruff and pytest;
* fixture generation, committed-manifest check and archive validation;
* Node 20 + scratch-vm harness self-tests;
* Lua 5.4.7 built from source plus the `tests/clua` conformance suite;
* the gcc `c/` build and `tests/clua` under `slc`;
* a heavy differential job that builds both runtimes and runs the full test
  tree.
