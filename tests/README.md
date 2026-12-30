# Verification harness

The test drivers are Lua 5.4 plus the Node scratch-vm reference runner. No
Python is needed.

| Path | Purpose |
|---|---|
| `fixtures/` | Committed 45-scenario `.sb3` corpus, catalog and SHA-256 checksums |
| `fixtures/verify.lua` | Validates the corpus against the catalog |
| `harness/run_sb3.js` | Headless scratch-vm reference runner and trace producer |
| `harness/compare_traces.lua` | SPEC 4.1 trace comparator |
| `harness/differential.lua` | Decompiles every fixture with C `s2l`, runs the generated Lua and scratch-vm, compares traces |
| `harness/roundtrip.lua` | Decompiles every fixture, compiles it back to `.sb3`, compares scratch-vm traces |
| `clua/run_conformance.lua` | Runs the 50 conformance scripts under stock Lua and `slc` |
| `clua/gc.lua` | GC and stack stress test |
| `stdlib/run.lua` | Stdlib tests plus trace schema, trace-env and `main.lua` entry checks |
| `stdlib_ext/run.lua` | `scratch.pen`, `scratch.font`, `scratch.assets`, `scratch.vec`, `scratch.util`, `scratch.obj` and `scratch.mesh` tests |
| `stdlib_ext/mast3d_parity.lua` | Standalone: Mast 3D's own loader and filler against `scratch.obj` and `scratch.mesh` (needs a decompile) |
| `lua_to_sb3/run.lua` | Compiles the 20 compiler fixtures with the C compiler and checks the scratch-vm state |
| `lua_to_sb3/run_e2e.lua` | Compiles the native-Lua projects under `projects/` with `s2l`, runs them in scratch-vm and directly under Lua (and `slc`), and compares traces frame-for-frame |
| `c_decompiler/run.lua` | Layout, determinism, line-cap and dispatch-shim checks for the C decompiler |
| `c_decompiler/helper_defs.lua` | Pure-Lua helper definitions, runtime semantics and `decorate()` alias insertion |
| `acceptance_real.lua` | Real projects (four core plus the eight-project breadth set): decompile, syntax-check, run, trace schema |
| `idiomatic_lua.lua` | Real and breadth projects: decompiles fresh and enforces zero `scratch.*` member accesses in emitted Lua; `--golden` scans decompiled trees and `--self-test` scans committed golden and corpus files |
| `idiomatic_scan.lua` | Lexical scanner and project scanner used by the idiomatic gate |
| `idiomatic_selftest.lua` | `--self-test` runner: runs scanner and form cases, checks `display_name`, and scans committed golden/corpus files |
| `idiomatic_selftest_scanner.lua` | Scanner rule cases (headers, comments/strings, require/dispatch/indirect detection, table keys, labels/goto, reserved names, Lua 5.4 escapes) |
| `idiomatic_selftest_forms.lua` | Emitted-form allowlist cases (helpers/rebindings, loops and hoisted list lengths, metadata, numeric-only, `nan_zero`, `gt_num`, CSE locals, raw/multi-local aliases, pen, string-builder, zero-write, temp-local, dynamic-variable forms) |
| `idiomatic_forms/` | Representative emitted-form corpus (finiteness reads, native operators, NaN guards, `nan_zero`/numeric-only direct and promoted/warp-cache forms, numeric-only `_warp_yield`, `gt_num`, hoisted list lengths, CSE locals, multi-local and raw receiver aliases, stage-receiver forms, helper shapes/aliases/rebindings, show/hide methods, string costume literals, warp loop-local promotion, renamed metadata, monitor `key` metadata, zero raw writes, pen methods, string-builder loops, dynamic variable methods, temp-local numeric writes, raw comparisons, reserved-name fixtures) scanned by `idiomatic_lua.lua --self-test` |
| `reliability/run.mjs` | One command runs every gate and prints a pass/fail table (`--quick`, `--only`, `--skip`) |

## Requirements

* Lua 5.4 (`LUA=/path/to/lua5.4`).
* Node 20+ with `scratch-vm` 5.0.300 and `jszip` resolvable for the reference
  runner. On the development device they live at
  `~/.capy/work/ref/node_modules`; elsewhere set `NODE_PATH`.
* A built `bin/s2l` and `c/bin/slc` (`make s2l slc`), plus
  `tests/c/compile_host` (`make compile-host`) for the compiler fixtures.
* Every driver names its temporary files with a unique per-process token, so
  concurrent runs on the same machine do not collide.

## Reliability run

`node tests/reliability/run.mjs` runs every gate in this directory in one pass
and prints a pass/fail table (and writes `build/reliability/report.json`):
fixtures, stdlib, stdlib_ext, conformance, compiler, differential, roundtrip,
golden, helper-defs, layout, acceptance (core and breadth projects), idiomatic,
fuzz, e2e, host ctest, wasm smoke and the comparison suite. It builds `s2l`, `slc` and
`compile_host` when they are missing. Use `--quick` for the fast subset (which
skips the idiomatic gate), `--only a,b` or `--skip a,b` to select gates, and
`--lua`, `--node-path`, `--real`, `--breadth`, `--seed` and `--fuzz-cases` to
point at local toolchains and projects. A gate that exits 77 (no projects
available) is reported as SKIP.

The `host` gate builds `src/host` and runs ctest. Before ctest it decompiles the
game2048, mast3d and physics projects from `--real` into
`build/reliability/host-assets` and points `TEMP`/`TMP` at that directory, so
the `image` and `audio` tests find the reference assets the way CI does; the
directory is removed when ctest passes. The `comparison` gate runs
`tests/comparison/run.mjs --skip-perf` (the TurboWarp performance comparison
and `bench` are Windows-only).

## Fixture corpus

The 45 deterministic `.sb3` archives are committed under
`tests/fixtures/generated/` together with their per-fixture manifests and
scripted-input files. `tests/fixtures/checksums.txt` holds the SHA-256 of every
archive; CI verifies it with `sha256sum -c` so a corrupted fixture fails
loudly. New fixtures are added deliberately to the corpus, not regenerated.

```sh
sha256sum -c tests/fixtures/checksums.txt
lua tests/fixtures/verify.lua
```

The catalog covers motion, looks, sound, events, clones, control, custom
blocks, sensing, operators, variables/lists, pen, multiple sprites and layer
order, including ask-and-wait/answer, stop scopes, `sensing_current`,
`days_since_2000`, `username`, `loudness`, colour-collision reporters, sprite
click hats, and `control_for_each`.

## Reference runner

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
--inputs FILE       scripted keys/mouse/answers/clicks/username/loudness
--summary FILE      final-state summary (default stderr, suppressed by --quiet)
--auto-answer TEXT  answer any pending ask-and-wait automatically
--clock-local TIME  pin new Date() to local YYYY-MM-DDTHH:MM:SS + virtual time
--loop-mode frame   one full thread pass per frame (default)
--loop-mode vm      native-ish 25 synthetic ms work budget per frame
--fields required   required target fields only (default)
--fields all        also emit volume/effects/say/pen_down
--vars FILTER       all (default), none, or comma-separated glob names
--lists FILTER      all (default), none, or comma-separated glob names
--quiet             suppress the summary
```

The trace is one compact JSON object per frame, matching SPEC 4.1. With
`--fields required` each target contains exactly the required fields:

```
name clone x y direction size visible costume variables lists
```

and the top-level object contains `frame`, `targets`, `timer`, `answer`,
`mouse`, `clones`. `--fields all` additionally emits `volume`, `effects`,
`say`, `pen_down`; reference traces never emit pen geometry because there is
no renderer.

### Inputs

```json
{
  "keys": [{"frame": 2, "key": "space", "down": true}],
  "mouse": [{"frame": 3, "x": 10, "y": 20, "down": true}],
  "clicks": [{"frame": 5, "x": 0, "y": 0}],
  "answers": [{"frame": 6, "answer": "42"}],
  "username": [{"frame": 1, "username": "Ada"}],
  "loudness": [{"frame": 0, "loudness": 30}, {"frame": 4, "loudness": 50}]
}
```

If `--inputs` is omitted, `run_sb3.js` looks for
`<project>.inputs.json` next to the `.sb3`.

### Determinism model

* `Date.now()` is `frame * 1000/fps`, starting at 0. `runtime.currentMSecs`
  follows it, so wait/glide/timer timing is virtual. `new Date()` uses the
  same virtual instant, or `--clock-local` (local `YYYY-MM-DDTHH:MM:SS`) plus
  the virtual elapsed time when a fixture pins the calendar clock. The Lua
  runtime reads the matching `S2L_CLOCK_LOCAL` environment variable for
  `sensing_current` and `days_since_2000`.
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
* Several scratch-vm 5.0.300 headless quirks are patched: `setSize` without a
  renderer, bounding-box touching, sprite click picking from the patched
  bounds, backdrop-switch-and-wait stack capture, sound volume/effect
  promises, and host-supplied `username`/`loudness` (the headless VM has no
  audio engine, so `sensing_loudness` would otherwise report -1). The headless
  `setSize` patch applies the same costume-dimension clamp as Scratch's
  renderer and the Lua runtime (using the costume `w`/`h` metadata from
  `project.json`); it falls back to the raw size when dimensions are unknown.
* The same fixture run twice produces byte-identical traces.

## Compare traces

```sh
lua tests/harness/compare_traces.lua a.jsonl b.jsonl
lua tests/harness/compare_traces.lua a.jsonl b.jsonl --tolerance 1e-6
lua tests/harness/compare_traces.lua a.jsonl b.jsonl --ignore 'targets[*].say'
lua tests/harness/compare_traces.lua a.jsonl b.jsonl --ignore-target-order
lua tests/harness/compare_traces.lua a.jsonl b.jsonl --ignore-hidden-vars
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
  the frame prefix (`targets[*].x` matches `$[0].targets[1].x`);
* `--ignore-hidden-vars` skips compiler-generated variables and lists whose
  names contain `$` (used by the roundtrip harness).

Exit status is 0 on equality, 1 on a mismatch, 2 on a usage/read error. The
first `--max-diffs` differences are printed as `path: left != right`.

## Differential harness

```sh
LUA=/path/to/lua5.4 lua tests/harness/differential.lua
LUA=/path/to/lua5.4 lua tests/harness/differential.lua --only motion_basics
```

For every fixture the driver decompiles the `.sb3` with C `s2l`, synthesizes
`inputs.lua` from the catalog, runs the generated `main.lua` under stock Lua,
runs the reference `run_sb3.js`, and compares the traces. `--keep` leaves the
decompiled project in place for inspection.

## Conformance and stdlib

```sh
make -C tests/clua LUA=/path/to/lua5.4
make -C tests/clua LUA=/path/to/lua5.4 SLC=/path/to/slc
make -C tests/clua LUA=/path/to/lua5.4 gc
LUA=/path/to/lua5.4 lua tests/stdlib/run.lua
LUA=/path/to/lua5.4 lua tests/stdlib_ext/run.lua
```

The conformance runner compares stdout and exit status for every
`tests/clua/conformance/*.lua` under stock Lua and `slc`. The stdlib runner
also validates the trace JSON schema, the `S2L_TRACE_LISTS`/`S2L_TRACE_PEN`
switches and the `S2L_FRAMES`/`S2L_TRACE` `main.lua` entry.

## Compiler fixtures

```sh
make compile-host
LUA=/path/to/lua5.4 lua tests/lua_to_sb3/run.lua
```

Each `tests/lua_to_sb3/fixtures/*.lua` is compiled with
`tests/c/compile_host`, run under scratch-vm for its expected frame count, and
checked against the same final-state table the old test suite used.

## End-to-end forward project

```sh
LUA=/path/to/lua5.4 lua tests/lua_to_sb3/run_e2e.lua
```

The default run covers two hand-written native-Lua projects:

- `tests/lua_to_sb3/projects/pen_garden.lua` exercises four targets, pen,
  clones, broadcasts, lists, operators, sensing and looks.
- `tests/lua_to_sb3/projects/input_lab.lua` exercises the scripted input
  surface: key hats, `key pressed?`, mouse state, sprite and stage clicks,
  touching mouse-pointer, drag mode, ask-and-wait answers, rapid key repeats,
  held and simultaneous keys, mouse drags, clicks on a moving sprite, outside
  clicks and an input arriving on the same frame as a broadcast.

The runner compiles each project with `bin/s2l`, runs the resulting `.sb3` in
scratch-vm, runs the same Lua directly under `stdlib/scratch.lua` (and under
`c/bin/slc` when built), and compares the traces with
`tests/harness/compare_traces.lua`. It defaults to 45 frames, seed 12345 and
`--fields all`; `--project` runs one project, and `--inputs`, `--frames`,
`--seed`, `--fields`, `--lua`, `--node`, `--s2l`, `--slc` and `--keep`
override the defaults.

Input plans are declarative JSON. The runner normalizes them once and feeds
the same event stream to both engines:

| Field | Shape | Meaning |
|---|---|---|
| `keys` | `{frame, key, down}` | raw key down/up; repeated down events fire key hats again |
| `key_presses` | `{frame, key, duration?}` | down at `frame`, up at `frame + duration` (default 1) |
| `mouse` | `{frame, x?, y?, down?}` | mouse move and/or button state; omitted coordinates keep the current position |
| `clicks` | `{frame, x?, y?}` | one-frame click: down on `frame`, up on `frame + 1` |
| `drag` | `{start, end?, from_x, from_y, to_x, to_y}` | button down at `start`, interpolated moves through `end`, release at `end + 1` |
| `answers` | `{frame, answer, force?}` | ask-and-wait answer delivered when a question is pending |

Mouse coordinates are clamped and rounded to the stage bounds, and clicks
outside the stage do not start click hats, matching scratch-vm.

## Decompiler layout

```sh
LUA=/path/to/lua5.4 lua tests/c_decompiler/run.lua
```

Decompiles the committed corpus twice at `-O3`, checks determinism, the
`project.lua`/`main.lua`/`stage.lua`/`sprites/`/`assets/<target>/` shape, the
1000-line script cap, and the absence of dispatch shims.

## Acceptance

```sh
LUA=/path/to/lua5.4 lua tests/acceptance_real.lua
```

The four real projects are not checked in. Put them in `$S2L_REAL_DIR`
(default `~/.capy/work/ref/real`) as `blank.sb3`, `game2048.sb3`,
`physics.sb3` and `mast3d.sb3`. The driver decompiles each with C `s2l`,
checks the emitted code for dispatch shims, syntax-checks it with Lua, runs it
headlessly and validates the trace schema. It exits 77 when no projects are
available.

## Idiomatic Lua gate

```sh
LUA=/path/to/lua5.4 lua tests/idiomatic_lua.lua
lua tests/idiomatic_lua.lua --real ~/.capy/work/ref/real --breadth ~/.capy/work/scra40/projects
lua tests/idiomatic_lua.lua --only game2048,mast3d --s2l bin/s2l --json --keep
lua tests/idiomatic_lua.lua --golden tests/c_decompiler/golden
lua tests/idiomatic_lua.lua --self-test
```

The gate discovers every `*.sb3` in the real and breadth sets (deduplicated and
sorted by file name, not a fixed project list), decompiles each fresh on every
run with `bin/s2l` (or `--s2l PATH`), and scans every emitted `*.lua`; stale
output is never measured. `--dir` overrides both sets, `--only a,b` filters by
project name with or without `.sb3`, and `--real` and `--breadth` default to
`~/.capy/work/ref/real` and `~/.capy/work/scra40/projects`. `--golden DIR`
scans each immediate subdirectory of `DIR` containing `project.lua` or
`main.lua` as a project without decompiling and needs neither projects nor
`s2l`; relative paths including `.` resolve against the working directory.
`--self-test` runs the scanner rule cases from
`tests/idiomatic_selftest_scanner.lua` and emitted-form cases from
`tests/idiomatic_selftest_forms.lua`, checks `display_name`, and scans
`tests/c_decompiler/golden` and `tests/idiomatic_forms` (failing if either
corpus is missing or empty).

Strict rule: each emitted file may carry at most one leading
`local <name> = require("scratch")` header and zero member accesses on that
local or on `scratch` anywhere else in the emitted Lua (`scratch.*`,
`runtime.*`, `scratch[...]`, bare tokens and extra `require("scratch")` all
count). `main.lua` is the only exception: it may also bind
`local run = <name>.run` once for the runtime bootstrap; the alias must be an
unindented top-level line before other code. Script bodies use
native Lua control flow, operators, `math.*`, `string.*`, tables and plain
local helper functions; where Scratch semantics genuinely differ, a local
helper or target method with an idiomatic name is used instead. Comments and
string literals are stripped before scanning, including comments between
tokens (`require --[[c]] ("scratch")`, `package.loaded[ --[[c]] "scratch"]`),
and member calls with comments between the dot/colon and the name
(`obj. --[[c]] require("scratch")`) remain member calls. String arguments and
keys are parsed as recursive string expressions (parenthesized and concatenated
parts such as `require("scr" .. ("atch"))`, `package.loaded["scr" .. ("atch")]`,
`vm[("r" .. "un")]`, `exec{["o" .. ("p")] = "add"}`) and decoded with Lua 5.4
escapes (`\u{...}`, `\z`, decimal and `\x`). The scanner also flags
dispatch/indirect VM patterns such as `vm.run`, `vm:run`, `vm["run"]`,
`exec{op=...}`, `exec({op=...})`, `exec{["op"]=...}`, `opcode`, `blocks[...]`,
`dispatch(...)`, `package.loaded["scratch"]`, `_G`/`_ENV` scratch access,
`_G["require"]("scratch")`/`_ENV["require"]("scratch")` and
`rawget(_G, "scratch")`. Table keys, function names, labels and `goto` targets
are not variable references, so reserved names used as metadata keys,
procedure names or labels do not produce false positives; multi-local and
multi-assignment names inside a table-constructor function body are still
tracked as variables. Bracket accesses report the receiver they use
(`scratch[expr]`, `runtime[expr]`).

The scanner and its self-test/corpus cover the emitted forms: shared
`helpers.lua` requires and aliases (including the full helper-name set,
`gt_num` definition/export, `if jit then jit.off(gt_slow) end`, procedure-local
rebindings `local gt_num = gt_num`, `local nan_zero = nan_zero`,
`local to_number = to_number`, `local min = to_number(min)`, and
`list_index_state`/`number_raw`/`compare_values` shapes), split
script/procedure modules, strided loops, splitter loops using
`string.find(..., 1, true)`/`string.sub`, compaction and reverse delete-all
loops, warp context (`self:warp_tick()`, `stage:warp_tick()`, `warp = true`),
hoisted aliases (`_vars`/`_n`/`_s`/`_sn`/`_ss`, `_vars = self.vars_raw`,
`_svars = stage.vars_raw`, `_2`-suffixed names, multi-local
`local vars, n = self.vars, self.n`, `vars, lists`, `n, lists` and
`vars, n, lists`, `local _n = n`, `local _vars = vars`,
`local stage = self.stage`), CSE locals (`local _cse1 = list_index_of(...)`,
`local _cse2 = string.sub(to_string(...), 2, 2)`), and renamed
procedure/list/variable metadata (`variable_names`/`variable_order`,
`list_names`/`list_order`, bracket keys such as `["x$2"]`, `procedures`
entries with `stops = false`). Finiteness
forms are covered too: finite list reads `(list[i] or 0)`,
`((list[i] or 0) + 0)`, `(list[math.floor(i)] or "")`,
`(tonumber(list[i] or "") or 0)`, `(tonumber(list_item(...)) or 0)`,
`nan_zero((list[i] or 0) + 0)` and `to_number((list[math.floor(i)] or ""))`,
native comparisons/arithmetic on finite reads, raw numeric comparisons
(`ly > _n._j0 * lx + _n._j1`, `_n.doJump > self:timer()`), numeric call
arguments without `to_number` (`sin(self:of(...))`, `self:goto_xy(self:mouse_x(), ...)`),
boolean `tostring(...)` concatenation, NaN-free numeric list reads, NaN guards
and their removal (`x ~= x and 0 or x`, `x == x and x or 0`),
cap- and loop-hoisted list lengths (`local items_len = #items`,
`local resize_len2 = #resize`, `local tags_len_2 = #tags`,
`if items_len < 200000 then ... end`, `for _ = 1, image_buffer_len2 do`,
`for i = 1, data_stream_len3 do`, `if idx <= resize_len2 then list[idx] = ...`,
`if idx >= 1 and idx <= tags_len then table.remove(tags, idx) end`),
the helper preamble (`local type = _G.type`, `local tonumber = _G.tonumber`, ...),
cached global/list aliases (`stage.vars_raw.*`, `stage.lists.*`, `self.lists[...]`),
promoted raw write-backs (`self.vars_raw.i = ...`, `stage.vars_raw.i = ...`,
`_vars.i = ...`, `_svars.goon = ...`) and `_warp_yield` global returns. Show/hide methods are covered too:
`self:show_variable("score")`, `self:hide_variable("score")`,
`self:show_list("items")`, `self:hide_list("items")` with the optional
`"global"` scope argument and the `stage:` receiver; string costume/backdrop
literals (`self:switch_costume("2")`, `self:switch_backdrop("3")`,
`self:switch_backdrop_and_wait("4")`); warp loop-local promotion
(`local x = self.vars_raw.x`, `local x_num = self.n.x`, `for i = 1, #list do
x = list[i]; x_num = x ~= x and 0 or x end`, write-back `self.n.x = x_num` /
`self.vars.x = x`); `nan_zero(...)` helper calls and aliases; numeric-only
direct forms (`local _n = self.n`, `local _sn = stage.n`, `_n.x = 5`,
`_n.i = _n.i + 1`, `_n.read_local = _n.score`, `_n.read_global = _svars.score`,
`_n.length = #"hello"`, `_n.m13 = 10 ^ (2)`, `_n.r1 = self:random("0.0", "1.0")`,
`_n.b_x = self:of("x position", "B")`, `_n.idx = list_index_of(items, "cc")`,
`_n.empty_len = #empty`, `for i = 1, math.ceil(to_number(_n.n)) do`,
`if #log < 200000 then log[#log + 1] = _n.i end`, direct `self.n.cnum = ...`,
`self.n.phase = 0`, `self.n.coin = self:random(0, 1)`, `self.n.hat_fired = 1`,
`self.n.in_proc = 1`, inline and multiline `numeric_only = { ... }` metadata),
promoted/warp-cache numeric-only locals (`local warp_count = _n.warp_count`,
`local depth = _n.depth`, `local result = _n.result`,
`local warp_depth = _n.warp_depth` and their write-backs), the numeric-only
`_warp_yield` helper shape (`local function _warp_yield(self, x) self.n.x = x
self:yield() return self.n.x end`), `gt_num(...)` helper calls and aliases,
stage-receiver forms (`stage.n`/`_sn`, `stage.vars`/`_svars`,
`stage:show_variable`, `stage:show_list`, `stage:switch_backdrop`; stage
targets never emit `numeric_only`, and stage scripts use
`stage.vars`/`_svars = stage.vars` for ordinary writes and
`stage.vars_raw`/`_svars = stage.vars_raw` for promoted raw write-backs),
monitor `key = ...` metadata for aliased variables/lists (including `key = "out"`
for unaliased names in a target with aliases) and no key for unaliased targets,
zero raw writes (`self.vars.x = 0`, `_vars.x = 0`, `stage.vars.score = 0`,
`_svars.x = 0`), pen methods (`pen_clear`/`pen_down`/`pen_up`, `set_pen_color`,
`set_pen_color_param`, `change_pen_color_param`, `set_pen_size`/`change_pen_size`,
`set_pen_shade`/`change_pen_shade`, `set_pen_hue`/`change_pen_hue`, `stamp`),
string-builder loops (`_sb`, `_sb[#_sb + 1]`, `table.concat`, `set_var`), dynamic
variable methods (`self:set_var`, `stage:set_var`, `self:get_var`, `stage:get_var`,
`self:change`, `self:set`, `self:get`), temp-local numeric writes
(`local temp_x_2 = ...; _n["temp x"] = temp_x_2 ~= temp_x_2 and 0 or temp_x_2;
_vars["temp x"] = temp_x_2`), reserved-name metadata/variable/list/procedure
fixtures, `nan_zero` in `_warp_yield` and parameter positions, and procedure
`stops = false` metadata. The scanner
is lexical: it strips comments and strings and checks
scratch/runtime/dispatch/indirect patterns; it does not prove loop/control
idiom, finiteness/helper selection, rename metadata correctness, or split
structure.

The run ends with a summary such as
`idiomatic: 0/12 projects clean, 463 scratch.* references (35 names)`. On
failure it lists every offending file with per-scratch-name counts. Exit codes:
0 when every project is clean, 1 on any violation or decompile failure, 77
when no projects are available (skip), and 2 on usage errors. `--only a,b`
restricts the project selection, `--keep` preserves the freshly decompiled
output, and `--json` prints machine-readable results.

CI provisions the real and breadth projects with `tests/fetch_projects.mjs`
(see `## CI`) and runs the idiomatic gate through
`tests/real_projects_gate.mjs --gate idiomatic` on freshly decompiled output;
the `idiomatic-selftest` job runs `--self-test`, which now also scans
`tests/c_decompiler/golden` and `tests/idiomatic_forms`. Provisioning failures
and any nonzero gate exit, including 77, fail CI, so the gate always enforces
zero `scratch.*` references on real projects. Locally, the reliability runner
treats exit 77 as SKIP and `--quick` skips the idiomatic gate.

## Known limitations / spec gaps

* **Pen geometry is not traced by the reference.** Without a renderer the VM
  does not record line segments; `pen_down` is traced. Differential comparison
  skips `pen` when one side omits it.
* **Colour collision is not modelled.** `touching color` / `color is touching
  color` return false in the reference and in the Lua runtime; the
  `sensing_color_collision` fixture exercises both reporters and the boolean
  path, and bounding-box touching is modelled by the reference harness (the Lua
  runtime uses pixel-accurate costume hit testing for mouse-pointer touching
  when the asset is available).
* **Sprite click hats use bounding-box picking headlessly.** The reference
  runner patches `mouse._pickTarget` to pick the topmost visible target whose
  patched bounds contain the click, matching the Lua runtime's
  `click_target()`; `event_sprite_click` covers a sprite click and a stage
  click outside the sprite.
* **`control_for_each` covers the numeric form.** scratch-vm 5.0.300
  implements the Scratch 2 numeric `doForLoop` form, while SPEC 3.4 describes
  list iteration (`for_each(var, list)`); the `control_for_each` fixture
  exercises integer, fractional and variable numeric counts.
* **Wall-clock sensing is pinned for differential tests.** `sensing_current`
  and `days_since_2000` use the fixture's `clock_local` value (passed as
  `--clock-local` and `S2L_CLOCK_LOCAL`); `username` and `loudness` use
  scripted host inputs. Outside the harness the Lua runtime keeps the wall
  clock and its 0 loudness default.
* **Hat start order** follows scratch-vm (front-most target first).
* The default `--fields required` trace omits optional target fields; use
  `--fields all` when validating `volume`/`effects`/`say`/`pen_down`.

## CI

`.github/workflows/ci.yml` runs on pushes and pull requests to `main` with
`contents: read` permissions and cancels superseded runs. Every gate is a
required job: no step uses `continue-on-error`, and no nonzero exit (including
exit 77) is treated as a pass.

| Job | Check name | Runner | Gate |
|---|---|---|---|
| `fixtures` | Fixture corpus | ubuntu-latest | fixture checksums, corpus validator, decompiler layout and golden outputs |
| `lua` | Lua 5.4 conformance | ubuntu-latest | Lua 5.4.7 built from source plus `tests/clua` |
| `c-interpreter` | C interpreter conformance | ubuntu-latest | `c/` build, `slc` conformance and GC stress |
| `stdlib` | Lua stdlib | ubuntu-latest | stdlib and stdlib extension suites |
| `compiler` | Compiler fixtures | ubuntu-latest | compiler fixtures, end-to-end forward project and seeded differential fuzzer |
| `differential` | Differential sb3 vs Lua | ubuntu-latest | fixture differential and roundtrip harnesses under scratch-vm |
| `wasm` | WASM engine parity | ubuntu-latest (Node 24) | rebuilds `s2l_engine.wasm` with Zig 0.15.2 and runs `wasm/smoke.mjs` on the committed and fresh modules plus `examples/wasm_numbers.lua` |
| `idiomatic-selftest` | Idiomatic scanner self-test | ubuntu-latest | `lua5.4 tests/idiomatic_lua.lua --self-test` (scanner unit tests plus `tests/c_decompiler/golden` and `tests/idiomatic_forms`) and `lua5.4 tests/c_decompiler/helper_defs.lua` |
| `provision-projects` | Provision real projects | ubuntu-latest | pinned projects fetched and SHA-256 verified into `build/provisioned` |
| `real-projects` | Real projects (`gate` `i/3`) | ubuntu-latest | 3x3 matrix over acceptance, roundtrip and idiomatic gates on freshly decompiled core and breadth projects |
| `windows-host` | Windows host and exe input | windows-latest | `src/host` build, `ctest` with input/ui/pen/stdlib/verify_selftest asserted present, packaged-exe input, mast3d mouse, loader render and stage UI gates |
| `windows-host-slc` | Windows host (slc backend) | windows-latest | `src/host` build with `-DS2L_ENGINE_BACKEND=slc` and `ctest` over stdlib/input/ui/pen/verify_selftest |
| `linux-host` | Linux host and UI gate | ubuntu-latest (Node 24) | provisioned core decompile, X11/ALSA host build, full 15-test `ctest` under Xvfb, packaged-exe input, mast3d mouse, loader render and stage UI gates |
| `comparison` | Comparison suite | windows-latest (Node 24) | host + `s2l` build, `tests/comparison/run.mjs --skip-build --skip-profile --skip-perf --strict-fuzz` over the provisioned core projects |
| `perf-gate` | Perf regression gate | windows-latest | `bin/s2l.exe` and `build/bench/bench.exe` built, `tests/perf_gate.mjs` thresholds enforced; quality-1 key-plan warnings are fatal |

### Project provisioning

The core set (`blank`, `game2048`, `physics`, `mast3d`) and the breadth set
(`paint-with-gobo`, `raycaster`, `music-maker`, `pen-platformer`,
`frog-clicker`, `dodge-the-stars`, `jupiter`, `paper-minecraft`) are pinned in
`tests/projects_manifest.json`, which records each project's Scratch ID or
repository source path and its SHA-256 checksum. `tests/fetch_projects.mjs`
materializes them as `<out>/core/<name>.sb3` and `<out>/breadth/<name>.sb3`:

```sh
npm install --no-save --no-package-lock --prefix build/sbdl @turbowarp/sbdl@7.0.0
node tests/fetch_projects.mjs --out build/provisioned --module-dir build/sbdl
node tests/fetch_projects.mjs --out build/provisioned --verify-only
node tests/fetch_projects.mjs --out build/provisioned --set core --only game2048 --force
```

Scratch projects are downloaded with `@turbowarp/sbdl@7.0.0`; `blank` is
copied from `tests/c_decompiler/fixtures/blank.sb3` and `physics` from the
committed snapshot at `tests/projects/physics.sb3`. Every archive's SHA-256 is
checked against the manifest. `game2048` (ID 382035329) and `mast3d` (ID
861541218) pin the archive observed when the manifest was written and report
upstream drift as a warning (`shaCheck: "warn"`) without failing; all other
projects are strict. A missing required project, a manifest entry without a
Scratch ID, a missing local source, a missing `@turbowarp/sbdl` module or a
strict checksum mismatch exits 1 (never 77). `--verify-only` checks an existing
output directory without network access.

CI caches `build/provisioned` with `actions/cache` under a key built from
`hashFiles('tests/projects_manifest.json', 'tests/projects/physics.sb3',
'tests/c_decompiler/fixtures/blank.sb3')`, so the downloads run once per
manifest revision and every downstream job restores the same files. If the
cache is missing, the job installs `@turbowarp/sbdl` into `build/sbdl` and
fetches again before running its gate.

### Real-project matrix

`provision-projects` must finish before the `real-projects` matrix, which runs
all three gates required on real freshly decompiled output across three shards
(`fail-fast: false`, so every leg reports):

```sh
make s2l
node tests/real_projects_gate.mjs --gate acceptance --shard 1/3 \
  --real build/provisioned/core --breadth build/provisioned/breadth
node tests/real_projects_gate.mjs --gate roundtrip --shard 1/3 \
  --real build/provisioned/core --breadth build/provisioned/breadth
node tests/real_projects_gate.mjs --gate idiomatic --shard 1/3 \
  --real build/provisioned/core --breadth build/provisioned/breadth
```

Ubuntu legs install `lua5.4` (`LUA=lua5.4`) and build `bin/s2l`; roundtrip
legs also install `scratch-vm@5.0.300` and `jszip@3.10.1` into
`build/ci-deps/node_modules` and export `NODE_PATH` to it.

### Host and engine gates

The two `windows-latest` host jobs install MinGW-w64 through
`msys2/setup-msys2@v2` (`mingw-w64-x86_64-gcc`, `cmake`, `ninja`,
`mingw-w64-x86_64-make`) and run their C builds inside the `msys2 {0}` shell.

`windows-host` builds the Win32 C11 runtime host and runs the full ctest suite,
asserting that the `input`, `ui`, `pen`, `stdlib` and `verify_selftest` tests
are registered before executing it. It then runs the packaged-exe input gate,
the mast3d mouse gate, the project-loader render gate and the stage UI gate
against freshly decompiled reference projects:

```sh
cmake -S src/host -B build/host -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build/host
ctest --test-dir build/host -N
ctest --test-dir build/host --output-on-failure
node tests/exe_input_gate.mjs --host build/host/scratchhost.exe \
  --injector build/host/test_input.exe
node tests/host_ui_gate.mjs --host build/host/scratchhost.exe \
  --injector build/host/test_input.exe
```

`windows-host-slc` builds the same host with `-DS2L_ENGINE_BACKEND=slc` and
runs the `stdlib`, `input`, `ui`, `pen` and `verify_selftest` ctests.

`linux-host` restores the provisioned core projects, builds the X11/ALSA host
on `ubuntu-latest` (default LuaJIT backend), decompiles game2048, mast3d and
physics into `$TEMP/out_*` for the asset-decoding ctests, and runs the full
15-test ctest suite, the packaged-exe input, mast3d mouse and stage UI gates
under Xvfb plus the project-loader render gate:

```sh
sudo apt-get install -y cmake ninja-build gcc make \
  libx11-dev libxext-dev libasound2-dev fonts-liberation xvfb xauth
cmake -S src/host -B build/host -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build/host -j 2
make -j 2 s2l
mkdir -p "$TEMP/out_2048" "$TEMP/out_mast3" "$TEMP/out_physics"
bin/s2l decompile build/provisioned/core/game2048.sb3 -o "$TEMP/out_2048"
bin/s2l decompile build/provisioned/core/mast3d.sb3 -o "$TEMP/out_mast3"
bin/s2l decompile build/provisioned/core/physics.sb3 -o "$TEMP/out_physics"
ctest --test-dir build/host -N
xvfb-run -a -s "-screen 0 1280x1024x24" ctest --test-dir build/host --output-on-failure
xvfb-run -a -s "-screen 0 1280x1024x24" node tests/exe_input_gate.mjs \
  --host build/host/scratchhost --injector build/host/test_input
xvfb-run -a -s "-screen 0 1280x1024x24" node tests/exe_mast3d_mouse_gate.mjs \
  --host build/host/scratchhost --injector build/host/test_input \
  --s2l bin/s2l --sb3 build/provisioned/core/mast3d.sb3
node tests/host_loader_gate.mjs --host build/host/scratchhost --s2l bin/s2l \
  --real build/provisioned/core --frames 20 \
  --projects game2048,mast3d,physics --exe
xvfb-run -a -s "-screen 0 1280x1024x24" node tests/host_ui_gate.mjs \
  --host build/host/scratchhost --injector build/host/test_input
```

`perf-gate` builds the decompiler and the benchmark harness against the same
provisioned core projects and fails when a measured metric exceeds its
threshold:

```sh
mingw32-make s2l CC=gcc OS=Windows_NT
cmake -S bench -B build/bench -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build/bench
node tests/perf_gate.mjs --real build/provisioned/core \
  --bench build/bench/bench.exe --host build/host/scratchhost.exe
```

### Local equivalents

`node tests/reliability/run.mjs` still orchestrates the same gates locally
against `~/.capy/work/ref/real` and `~/.capy/work/scra40/projects`; pass
`--real`/`--breadth` or point `tests/fetch_projects.mjs --out DIR` at a local
directory to reproduce the CI layout.
