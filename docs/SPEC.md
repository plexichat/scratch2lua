# scratch2lua — architecture and interface specification

Status: normative for this repository. Every component (C host and translators, Lua
runtime, C interpreter, test harness) implements this document. If an implementation
disagrees with this file, the file wins unless it is amended in the same change.

## 1. Goal

One Scratch project must be representable in two forms:

1. **`.sb3`** — the Scratch 3 project format (ZIP with `project.json` + assets), run by
   the Scratch VM.
2. **Lua** — a readable Lua 5.4 program that uses the bundled `scratch` stdlib, run by
   either stock Lua 5.4 or the bundled C interpreter (`slc`).

The two forms must be **behaviourally identical**: same variables, lists, sprite
positions/directions/sizes/visibility/costumes/effects, clone population, say/think
bubbles, pen geometry, broadcasts, timer and frame timing, and random sequence.

The toolchain is bidirectional:

```
.sb3  --decompile-->  Lua project  --compile-->  .sb3
```

`decompile` then `compile` is semantically idempotent. `compile` accepts the canonical
output of `decompile` plus a documented hand-written Lua dialect.

The **C interpreter** (`slc`) replaces the old Python runtime: it embeds a Lua 5.4
implementation written in C and executes generated projects headlessly with a
deterministic virtual clock, emitting JSON trace lines for verification.

## 2. Repository layout

```
src/                     C s2l host and translators
  main.c                 command line: decompile | compile | run | sb3info
  lua/s2l.lua            .sb3 -> canonical Lua translator
  lua/compile.lua        Lua -> .sb3 translator
  ast_export.c           C AST export for the Lua compiler
  sb3_writer.c           deterministic .sb3 writer
  host/                  runtime host (window, renderer, debug UI)
c/                       C Lua 5.4-compatible interpreter and slc host
stdlib/
  scratch.lua            complete runtime, including scratch.oo classes (metatable OOP)
  scratch/pen.lua        pen text, triangle, circle, polygon, line helpers
  scratch/assets.lua     PNG/SVG/WAV probing, image sampler, asset lookup
  scratch/vec.lua        Vec2/Vec3/Mat4 math used by 3D-style renderers
  scratch/util.lua       scalar maths, easing, angles, colour packing, PRNG
  scratch/obj.lua        Wavefront OBJ parser
  scratch/mesh.lua       textured triangle filler with a depth buffer
tests/
  fixtures/              committed .sb3 corpus, catalog and checksums
  harness/               scratch-vm reference runner, Lua trace compare, Lua differential
  clua/                  Lua conformance suite and GC stress
  lua_to_sb3/            compiler fixtures and Lua driver
  c_decompiler/          decompiler layout driver
docs/SPEC.md
examples/
```

## 3. Canonical Lua project format

### 3.0 Philosophy

The generated Lua is **ordinary Lua**, not a virtual machine that reads block names.
Every Scratch block becomes native Lua syntax where Lua has an equivalent:

- `if`/`elseif`/`else` for control_if / control_if_else.
- numeric `for`, `while` and `repeat` for Scratch loops (Scratch `repeat until` is a
  while-not loop, so the decompiler emits `while not cond do ... end`).
- native tables for variables and lists (`self.vars.score`, `self.lists.items[i]`).
- native `+ - * / %`, `== ~= < > <= >=`, `and or not`, `..` for operators where the
  semantics coincide; library calls only where Scratch coercion differs.
- ordinary Lua functions and methods for custom blocks (`self:jump(5)`).
- `self` is the current sprite target object; `scratch.stage` is the stage object.
- Classes and instances are ordinary Lua tables with metatables (`scratch.oo`).

#### 3.0.1 Typed variables and native operators (ruling)

Emitted Lua contains **no operator helpers**. `scratch.eq`, `scratch.ne`,
`scratch.add`, `scratch.sub`, `scratch.mul`, `scratch.div`, `scratch.mod`,
`scratch.gt`, `scratch.lt`, `scratch.gte`, `scratch.lte` and
`scratch.mathop` are banned from decompiler output. Operators are native Lua;
`mathop` folds to `math.*` at compile time because the operator name is a
literal in the block (`mathop("tan", x)` emits `math.tan(x)`). Reporters that
are functions rather than operators (`days_since_2000`, `mouse_x`, …) stay
calls.

Because Scratch variables are untyped strings-backed-by-numbers, the emitter
maintains **typed shadow state per variable** so operators can use the native
form on the right representation:

- Every variable keeps a **numeric shadow**: `self.n.score` holds the number
  form of `self.vars.score`. Writes go through `self:set_var("score", v)`
  (or the emitted assignment helper) which updates both; reads of the shadow
  are plain table reads.
- The canonical string form lives in `self.vars.score` as today and feeds
  string operations and the trace verbatim.
- A **lowercased string shadow** `self.s.score` supports Scratch's
  case-insensitive string equality; `==` on strings compiles to a
  lowercase-both-sides comparison on the string shadow.
- Assignment to a variable emits one call that refreshes all three forms
  (`self.vars.x`, `self.n.x`, `self.s.x`); the shadows are ordinary Lua
  assignments, not hidden runtime work.
- Arithmetic (`+ - * / %`) reads the numeric shadow and writes all forms.
- Comparison emits native `== ~= < > <= >=`: numeric when either operand is
  known-numeric (shadow read), otherwise the lowercase string comparison.
- Boolean operators are native `and or not`; `not` on a Scratch condition
  compiles to the native form of the condition's boolean rule, not a helper.
- List items keep the same three-form treatment per element for lists the
  emitter knows are numeric-heavy; string-only lists skip the numeric shadow.

The runtime keeps `scratch.set_var`/`scratch.get_var` for the reverse
compiler's legacy forms and for variables the emitter cannot shadow
statically; decompiled output uses them only for dynamic names
(`set_var(<< var >>, v)`).

The emitter may insert `scratch.yield()` at the end of a loop iteration so the thread
cooperates with the scheduler; this is a normal function call, not a DSL construct.
The reverse compiler strips a trailing `scratch.yield()` from a loop body and compiles
the native loop to the matching Scratch loop.

### 3.1 Example

A target lives in its own module. `sprites/Cat.lua`:

```lua
-- Generated by scratch2lua.
local scratch = require("scratch")

return {
  name = "Cat",
  x = 0, y = 0, direction = 90, size = 100,
  visible = true, draggable = false,
  rotation_style = "all around",
  layer_order = 1,
  current_costume = 0,
  volume = 100,
  costumes = {
    { name = "costume1", asset = "Cat/bcf454acf82e4504149f7ffe07081dbc.svg",
      resolution = 1, cx = 47, cy = 55, w = 94, h = 110 },
  },
  sounds = {},
  variables = { score = 0 },
  lists = { items = {} },
  procedures = {
    jump = {
      proccode = "jump %s",
      params = { { name = "height", type = "number", default = "" } },
      warp = false,
      body = function(self, height)
        self.y = self.y + height
        scratch.wait(0.1)
      end,
    },
  },
  scripts = {
    scratch.when_green_flag(function(self)
      self.vars.score = 0
      if self.x > 0 then
        self:move(10)
      else
        self:turn_right(15)
      end
      for _ = 1, 10 do
        self.vars.score = self.vars.score + 1
        self:jump(5)
        scratch.yield()
      end
      while true do
        self:next_costume()
        scratch.yield()
      end
    end),
  },
}
```

`stage.lua` has the same shape without the sprite fields, and `project.lua`
assembles the two (§3.7).

Rules:

- Every module starts with `local scratch = require("scratch")`.
- `project.lua` contains exactly one `return scratch.project{ ... }` expression at
  top level. Literal-only `local` declarations before it are allowed; `compile`
  must evaluate them.
- A target module contains exactly one `return { ... }` table.
- Tables use identifier keys when possible (`name =`), `["..."]` otherwise.
- Colors are numbers (`0xFF0000` or `16711680`).
- `asset` is the asset's path relative to the project directory's `assets/`, so
  it begins with the owning target's directory (§3.7).
- `asset` may be omitted for synthesized placeholder costumes/sounds.
- `w`/`h` are optional logical stage-unit costume dimensions used for bounds.


### 3.2 Target objects

`self` is the sprite target object for the running thread (on a clone, the clone's
object). The stage callback receives the stage object. The runtime also exposes it as
`scratch.stage`.

#### Variables and lists

- `self.vars.<name>` reads/writes a sprite variable. `stage.vars.<name>` or
  `scratch.stage.vars.<name>` reads/writes a global (stage) variable.
- `self.lists.<name>` is the list's **actual native Lua array**. It is 1-based and
  dense. `#self.lists.<name>` is its length. `self.lists.<name>[i]` reads an item;
  assigning writes it. Standard `table.insert`, `table.remove`, `table.concat` and
  `ipairs` work on it.
- Names containing spaces or Lua keywords use bracket syntax:
  `self.vars["my var"]`, `self.lists["my list"]`.
- Index semantics follow Scratch: list indices are rounded; `0`/negative are invalid;
  `"last"` means `#list`; invalid reads are `""`. The emitter uses direct array access
  when it can prove the index is a valid integer, and `scratch.list_item(list, i)` /
  `scratch.list_set(list, i, v)` otherwise.

#### Sprite properties

| Read | Write | Scratch block |
|---|---|---|
| `self.x` | `self.x = v` | motion_xposition / motion_setx |
| `self.y` | `self.y = v` | motion_yposition / motion_sety |
| `self.direction` | `self.direction = v` | motion_direction / motion_pointindirection |
| `self.size` | `self.size = v` | looks_size / looks_setsizeto |
| `self.visible` | `self.visible = true/false` | (read from state) / looks_show / looks_hide |
| `self.volume` | | sound_volume (write with `self:set_volume(v)`) |
| `self.costume_number` | | looks_costumenumbername (number) |
| `self.costume_name` | | looks_costumenumbername (name) |
| `self.backdrop_number` | | looks_backdropnumbername (number) |
| `self.backdrop_name` | | looks_backdropnumbername (name) |

Writes clamp/validate exactly like the corresponding block. `self.direction = v`
uses Scratch's modulo-360 normalisation; `self.x`/`self.y` use the runtime's fencing.

#### Methods (block calls)

Method calls on `self` map to blocks; the runtime resolves them on the current target.

| Lua | Scratch |
|---|---|
| `self:move(n)` | motion_movesteps |
| `self:turn_right(n)` / `self:turn_left(n)` | motion_turnright / motion_turnleft |
| `self:goto_(target)` / `self:goto_xy(x, y)` | motion_goto / motion_gotoxy |
| `self:glide_to(secs, target)` / `self:glide_to_xy(secs, x, y)` | motion_glideto / motion_glidesecstoxy |
| `self:point_towards(target)` | motion_pointtowards |
| `self:change_x(n)` / `self:change_y(n)` | motion_changexby / motion_changeyby |
| `self:bounce_on_edge()` | motion_ifonedgebounce |
| `self:set_rotation_style(style)` | motion_setrotationstyle |
| `self:say(msg)` / `self:say_for(msg, secs)` | looks_say / looks_sayforsecs |
| `self:think(msg)` / `self:think_for(msg, secs)` | looks_think / looks_thinkforsecs |
| `self:show()` / `self:hide()` | looks_show / looks_hide |
| `self:switch_costume(c)` / `self:next_costume()` | looks_switchcostumeto / looks_nextcostume |
| `self:switch_backdrop(b)` / `self:switch_backdrop_and_wait(b)` | looks_switchbackdropto / looks_switchbackdroptoandwait |
| `self:next_backdrop()` | looks_nextbackdrop |
| `self:change_size(n)` | looks_changesizeby |
| `self:set_effect(effect, n)` / `self:change_effect(effect, n)` | looks_seteffectto / looks_changeeffectby |
| `self:clear_graphic_effects()` | looks_cleargraphiceffects |
| `self:go_to_front_back(where)` / `self:go_forward_backward(n)` | looks_gotofrontback / looks_goforwardbackwardlayers |
| `self:play_sound(name)` / `self:play_sound_until_done(name)` | sound_play / sound_playuntildone |
| `self:stop_all_sounds()` | sound_stopallsounds |
| `self:set_volume(n)` / `self:change_volume(n)` | sound_setvolumeto / sound_changevolumeby |
| `self:set_sound_effect(effect, n)` / `self:clear_sound_effects()` | sound_seteffectto / sound_cleareffects |
| `self:create_clone(target)` / `self:delete_clone()` | control_create_clone_of / control_delete_this_clone |
| `self:touching(target)` | sensing_touchingobject |
| `self:touching_color(color)` | sensing_touchingcolor |
| `self:color_touching_color(a, b)` | sensing_coloristouchingcolor |
| `self:distance_to(target)` | sensing_distanceto |
| `self:ask_and_wait(question)` | sensing_askandwait |
| `self:set_drag_mode(mode)` | sensing_setdragmode |
| `self:of(property, object)` | sensing_of |
| `self:pen_clear()` / `self:stamp()` | pen_clear / pen_stamp |
| `self:pen_down()` / `self:pen_up()` | pen_penDown / pen_penUp |
| `self:set_pen_color(color)` | pen_setPenColorToColor |
| `self:set_pen_color_param(param, n)` / `self:change_pen_color_param(param, n)` | pen_setPenColorParamTo / pen_changePenColorParamBy |
| `self:set_pen_size(n)` / `self:change_pen_size(n)` | pen_setPenSizeTo / pen_changePenSizeBy |
| `self:set_pen_shade(n)` / `self:change_pen_shade(n)` | pen_setPenShadeToNumber / pen_changePenShadeBy |
| `self:set_pen_hue(n)` / `self:change_pen_hue(n)` | pen_setPenHueToNumber / pen_changePenHueBy |

Method names may also be called in functional form with the target as first argument
(`scratch.move(self, n)`); canonical output uses the method form.

#### Free functions and reporters

| Lua | Scratch |
|---|---|
| `scratch.wait(secs)` | control_wait |
| `scratch.broadcast(msg)` / `scratch.broadcast_and_wait(msg)` | event_broadcast / event_broadcastandwait |
| `scratch.stop_all()` / `scratch.stop_this_script()` / `scratch.stop_other_scripts()` | control_stop variants |
| `scratch.create_clone(target)` | control_create_clone_of (current target) |
| `scratch.delete_clone()` | control_delete_this_clone |
| `scratch.ask_and_wait(q)` / `scratch.answer()` | sensing_askandwait / sensing_answer |
| `scratch.key_pressed(key)` / `scratch.mouse_down()` | sensing_keypressed / sensing_mousedown |
| `scratch.mouse_x()` / `scratch.mouse_y()` | sensing_mousex / sensing_mousey |
| `scratch.timer()` / `scratch.reset_timer()` | sensing_timer / sensing_resettimer |
| `scratch.loudness()` / `scratch.username()` | sensing_loudness / sensing_username |
| `scratch.current(unit)` / `scratch.days_since_2000()` | sensing_current / sensing_dayssince2000 |
| `scratch.random(a, b)` | operator_random |
| `scratch.round(x)` | operator_round |
| `scratch.mathop(name, x)` | operator_mathop |
| `scratch.letter_of(i, s)` / `scratch.length(s)` / `scratch.contains(s, sub)` | operator_letter_of / operator_length / operator_contains |
| `scratch.yield()` | end the thread's turn for this frame |
| `scratch.unsupported(opcode, ...)` / `scratch.noop(opcode)` | extension/legacy no-ops |

`scratch.mathop` operators are exactly `"abs"`, `"floor"`, `"ceiling"`, `"sqrt"`,
`"sin"`, `"cos"`, `"tan"`, `"asin"`, `"acos"`, `"atan"`, `"ln"`, `"log"`, `"e ^"`,
`"10 ^"`. Convenience aliases `scratch.abs/floor/ceil/sqrt/sin/cos/tan/asin/acos/atan/ln/log/exp/pow10`
are accepted and emit the same blocks.

#### Native operators

Canonical output uses native operators when Scratch semantics match:

- `a + b`, `a - b`, `a * b`, `a / b`, `a % b` map to operator_add/subtract/multiply/
  divide/mod. Lua's `%` and Scratch's `mod` are both floored for numbers.
- `a == b`, `a ~= b`, `a < b`, `a > b`, `a <= b`, `a >= b` map to operator_equals
  (or its negation), operator_lt, operator_gt. Scripts that need Scratch's
  case-insensitive string comparison use `scratch.eq/lt/gt/le/ge`; the decompiler emits
  these only when a value is not statically numeric.
- `a and b`, `a or b`, `not a` map to operator_and/or/not after boolean coercion.
- `a .. b` maps to operator_join.
- Unary `-a` maps to `0 - a`.
- `math.floor/abs/ceil/sqrt` and the trig/log/exp functions map to the corresponding
  Scratch mathop when the call shape fits; `math.min`/`math.max` have no Scratch
  mathop and are compile errors (use an if/else comparison).

### 3.3 Scripts and hats

`scripts` is a list of hat descriptors. The callback receives the target object:

| Scratch hat | Canonical Lua |
|---|---|
| when green flag clicked | `scratch.when_green_flag(function(self) ... end)` |
| when key pressed | `scratch.when_key_pressed("space", function(self) ... end)` |
| when this sprite clicked | `scratch.when_this_sprite_clicked(function(self) ... end)` |
| when stage clicked | `scratch.when_stage_clicked(function(stage) ... end)` |
| when I receive | `scratch.when_broadcast("msg", function(self) ... end)` |
| when backdrop switches to | `scratch.when_backdrop_switches_to("name", function(self) ... end)` |
| when timer > / loudness > | `scratch.when_greater_than("timer", 5, function(self) ... end)` |
| when touching mouse-pointer / edge | `scratch.when_touching("_mouse_", function(self) ... end)` |
| when I start as a clone | `scratch.when_cloned(function(self) ... end)` |

### 3.4 Control flow

Canonical forms emitted by the decompiler (the reverse compiler also accepts the
native Lua constructs in section 3.6):

```lua
if cond then ... elseif cond then ... else ... end          -- control_if / if_else

for _ = 1, n do ... scratch.yield() end                     -- control_repeat
while true do ... scratch.yield() end                       -- control_forever
while not cond do ... scratch.yield() end                  -- control_repeat_until
while cond do ... scratch.yield() end                       -- control_while
while not cond do scratch.yield() end                       -- control_wait_until
for i = 1, #self.lists.items do                             -- control_for_each
  self.vars.item = self.lists.items[i]
  ...
  scratch.yield()
end
```

`n` is rounded like Scratch. The emitter may omit `scratch.yield()` only when the body
contains a construct that already yields on every iteration (for example `scratch.wait`);
otherwise it is required for timing. The reverse compiler removes a trailing
`scratch.yield()` before compiling the loop and compiles loops written without it too.

### 3.5 Custom blocks

```lua
procedures = {
  jump = {
    proccode = "jump %s",
    params = { { name = "height", type = "number", default = "" } },
    warp = false,
    body = function(self, height) ... end,
  },
}
```

Calls are ordinary method calls: `self:jump(5)`. The procedure key is the method name.
`params` gives the Scratch prototype order, names, types (`"number"`, `"boolean"` or
`"string"`) and defaults. Bodies may use recursion (`self:jump(n - 1)`). `warp = true`
means "run without screen refresh".

### 3.6 Native Lua constructs accepted by `compile`

To keep Lua natural, `compile` also lowers ordinary Lua:

- `local` variables (with or without an initializer) are lowered to uniquely named
  Scratch variables. Locals are lexically scoped: a `local` in a nested block or
  function shadows an outer binding without overwriting it. Locals in recursive
  procedures are documented as not re-entrant.
- Native tables/arrays created with `{}` and indexed by numbers are lowered to hidden
  Scratch lists when their shape is statically known; `table.insert/remove/concat`,
  `ipairs` and numeric `for` over them are supported. Keyed and nested tables are
  supported up to depth 2; deeper nesting is an error.
- Numeric `for`, `while`, `repeat ... until`, `break` in those loops, and nested void
  functions are lowered to blocks. `break` outside a loop is an error; `pairs` is not
  supported.
- Arithmetic/comparison/logical operators are lowered to operator blocks, and
  `math.random(a, b)` / `math.random(n)` lower to `operator_random`; zero-argument
  `math.random()` is an error.
- `scratch.not_(value)` lowers to `operator_not`; `scratch.unsupported(opcode, ...)`
  is a no-op statement when the opcode is a literal string.
- `print` is a compile error; use `self:say(...)` or `scratch.debug(...)`.

Classes from `scratch.oo` are supported in the Lua runtime only; `compile` does not
lower class definitions or method calls (see section 5.2).

### 3.7 Generated project directory and `main.lua`

A decompiled project is a directory. The layout is normative: a reader, the
runtime and the reverse compiler all depend on it.

```
project.lua              assembler: name, fps, broadcasts, stage, sprites
stage.lua                the stage target
sprites/<name>.lua       one file per sprite
sprites/<name>/<group>.lua   script modules, when a target needs splitting
data/<name>.lua          extracted list and string literals
assets/<target>/<md5ext> costume and sound assets, grouped by owning target
main.lua                 entry point (below)
stdlib/                  copy of the runtime's stdlib/ directory
README.md
```

`project.lua` is small and contains no target data. It names the project and
requires the targets:

```lua
-- Generated by scratch2lua.
local scratch = require("scratch")

return scratch.project{
  name = "My Project",
  fps = 30,
  broadcasts = { "start" },
  stage = require("stage"),
  sprites = {
    (require("sprites.Cat")),
  },
}
```

Rules:

- `stage.lua` and `sprites/<name>.lua` each contain exactly one
  `return { ... }` target table, with the fields of §3.1 minus the surrounding
  `stage = {` / `sprites = {` wrapper.
- `<name>` is the sprite's Scratch name reduced to a Lua identifier: every
  character outside `[0-9A-Za-z_]` becomes `_`, runs of `_` collapse, a leading
  digit is prefixed with `_`, and a Lua keyword gains a trailing `_`. Names that
  collide after that reduction get `_2`, `_3`, … in layer order. The real
  Scratch name is always the target's `name` field, so the file name is a
  stable, filesystem-safe handle and never the source of truth.
- `require` returns two values, so a sprite entry is parenthesised:
  `(require("sprites.Cat"))`. Without the parentheses a call in the last
  position of a table constructor expands both values and the sprite list gains
  a stray path string.
- `asset` is the path of the asset relative to the project's `assets/`
  directory, so it starts with the owning target's directory: `"Cat/abc.svg"`,
  `"stage/abc.svg"`. A shared asset is written once per owning target.
- `stdlib/` is copied into the output directory by the decompiler unless
  `--no-stdlib` is passed.

`main.lua` is uniform and works under stock Lua and `slc`, from any working directory:

```lua
local base = (arg and arg[0] or "main.lua"):match("^(.*[/\\])") or ""
package.path = base .. "stdlib/?.lua;" .. base .. "?.lua;" .. package.path
local scratch = require("scratch")
local project = require("project")

local frames = tonumber(os.getenv("S2L_FRAMES") or "")
local seed = tonumber(os.getenv("S2L_SEED") or "")
local trace = os.getenv("S2L_TRACE") == "1"
if frames or trace then
  scratch.run(project, { frames = frames, seed = seed, trace = trace })
else
  scratch.run(project)
end
```

`S2L_FRAMES` runs exactly that many frames and exits; without it, `scratch.run` runs
until all threads finish or the host stops it. `S2L_TRACE=1` prints one JSON trace line
per frame to stdout.

### 3.8 Script splitting and the line cap

No generated script file may exceed **1000 lines**. A target is emitted as a
single file when everything fits. When it does not, the target file keeps its
metadata, costumes, sounds, variables and lists, and its scripts and procedures
move into modules under `sprites/<name>/`:

```lua
  procedures = scratch.merge{
    "sprites.Cat.procedures_1",
    "sprites.Cat.procedures_2",
  },
  scripts = scratch.scripts{
    "sprites.Cat.green_flag",
    "sprites.Cat.broadcast_start",
  },
```

- `scratch.scripts{...}` concatenates the script lists its modules return.
- `scratch.merge{...}` merges the keyed tables its modules return; later modules
  win on a duplicate key.
- Each module contains exactly one `return { ... }` and nothing else.

Grouping is by hat:

| Hat | Module |
|---|---|
| when green flag clicked | `green_flag.lua` |
| when I receive *msg* | `broadcast_<msg>.lua` |
| when key pressed | `keys.lua` |
| when this sprite clicked | `clicked.lua` |
| when stage clicked | `stage_clicked.lua` |
| when backdrop switches to | `backdrop.lua` |
| when timer/loudness > | `greater_than.lua` |
| when I start as a clone | `cloned.lua` |

Broadcasts get a module each because a broadcast is the unit a reader looks for;
the other hats group by kind, so a sprite with twenty `when key pressed` scripts
gets one `keys.lua` rather than twenty five-line files.

The split is deterministic: groups appear in first-appearance order, scripts keep
their source order inside a group, and a group that still exceeds the cap is cut
at script boundaries into `<group>_1.lua`, `<group>_2.lua`, …. A single script
larger than the cap is emitted alone and its body is cut at statement boundaries
into `<group>_part_N.lua` modules, each returning `function(self)`, which the hat
requires as `local part_N = require("…")` and calls in order. That preserves the
thread, the yield points and the statement order because a plain Lua call neither
yields nor starts a new Scratch thread. A part module is a module like any other,
so it starts with `local scratch = require("scratch")` and may use `scratch.*`
helpers and `scratch.stage.vars` exactly as the hat file does.

Procedures split the same way into `procedures.lua` or `procedures_N.lua`, and
variables and lists move to `variables.lua` / `lists.lua` only if the metadata
alone would exceed the cap.

### 3.9 Data files

A literal too large to read in place is written to `data/<name>.lua` and
required from the script that uses it:

```lua
  lists = {
    WORLD_obj = require("data.WORLD_obj"),
  },
```

- A list with **64 or more items** is extracted. 64 lines of literal is already
  a wall in a script and a sixteenth of the line cap; below that, keeping the
  data where it is used is worth more than the file.
- A string of **1024 bytes or more** is extracted.
- Any literal whose emitted text exceeds **200 lines** is extracted.

A data file holds one `return` of the literal and nothing else, so it is data,
not script, and is exempt from the line cap: Mast 3D's `WORLD.obj` list is
40,813 items and stays one file. Identical literals share one data file; the
runtime copies list initial values, so sharing never aliases two lists.


## 4. Runtime contract (Lua stdlib)

- `require("scratch")` returns one table `scratch`.
- `scratch.project(spec)` validates and returns a normalized project object.
- Every script and procedure body receives its target object as `self`: a plain Lua
  table with native `vars`, `lists` and property/method access as described in section
  3.2. `stage`/`scratch.stage` is the stage target. There is no block-name interpreter:
  generated control flow is ordinary Lua, and block calls are ordinary methods.
- `scratch.yield()` ends the current thread's turn for the frame. Native loops emitted
  by the decompiler call it once per iteration; a loop body that contains a waiting
  block may omit it.
- `scratch.oo` implements classes/instances with metatables; `scratch.pen` provides
  pen text/triangle/circle/polygon helpers; `scratch.assets` probes PNG/SVG/WAV assets
  and samples images; `scratch.vec` provides Vec2/Vec3/Mat4 math; `scratch.util`
  provides scalar maths, easing, angles, colour packing and a PRNG; `scratch.obj`
  parses Wavefront OBJ; `scratch.mesh` fills textured triangles through the pen
  primitives. These are Lua-side utilities; `compile` lowers the documented subsets (section 5.2), and a call it
  cannot lower is a compile error rather than a silent no-op.
- `scratch.run(project, options)` runs it. `options`:
  `{ frames = n, trace = bool|function, seed = n, inputs = table, realtime = bool,
     answer = function(question) -> string, render = function(stage) }`.
- `scratch.step(project)` advances exactly one frame when running manually; `run` is a
  loop over `step` with optional sleeping.
- `scratch.trace(project)` returns a snapshot table for the current frame.
- `scratch.stop()` stops all scripts.
- A script thread is a coroutine; each loop iteration, `wait`, `glide`, `say_for`,
  `broadcast_and_wait`, `wait_until`, `ask_and_wait`, `play_sound_until_done`, and
  non-warp custom block calls yield according to Scratch VM rules.
- Deterministic scheduling model: every live thread is resumed at most once per frame
  (in target order), and a loop iteration always ends the thread's turn for that
  frame. This matches Scratch's observable behaviour for projects whose loops change
  something visible (Scratch requests a redraw, ending the frame), and is the
  documented approximation for pure-computation loops, which Scratch may run many
  times inside one wall-clock frame. Final state is equivalent; frame-by-frame traces
  for purely computational loops are compared on final state only.
- Warp procedures execute without per-block yields up to Scratch's 500 ms warp budget
  (measured in virtual milliseconds; loops yield only when the budget is exhausted).
- `stop_all()` stops all threads and removes clones; `stop_this_script()` terminates
  the current procedure call or script; `stop_other_scripts()` stops sibling scripts
  of the same target.
- Clone limit 300; clone creation copies variables, lists (by value), costumes/sounds
  metadata, position, effects, pen state; hats run on clones.
- Broadcasts are case-insensitive; `broadcast_and_wait` waits for all started
  receiver threads, including threads started on clones.
- Timer starts at 0 on green flag; `reset_timer` resets it; virtual milliseconds.
- Pen: per-target pen state; strokes are recorded in stage coordinates as
  `{x1,y1,x2,y2,color,size}` segments on the stage's pen layer; `pen_clear` clears;
  `stamp` records an imprint descriptor.
- Sound: `play_sound_until_done` waits for the sound duration from asset metadata
  (`samples/rate`), with a minimum of one frame; other sound blocks return
  immediately. Playback is simulated by default. A host may provide
  `scratch.audio_backend = function(asset, loops) ... end`; the C host implements WAV
  playback through the OS and leaves MP3 to timing simulation (no decoder).
- Sensing touching/distance/color use sprite bounding boxes derived from costume
  metadata (`cx`, `cy`, `w`, `h` when present) and stage bounds; the same approximation
  is used by the C interpreter. Mouse-pointer touching (`touching("_mouse_")`) tests
  the current costume's pixels when its asset is available (PNG/SVG, using the same
  hit test as click picking) and falls back to the bounding box otherwise; hidden
  sprites still touch the mouse pointer and stage edge, matching scratch-vm.
  Sprite-to-sprite touching and colour collision remain bounding-box/approximate.
- `loudness()` returns 0 unless a host supplies a value; `key_pressed`, mouse state,
  answer queue and timer are host-injectable for tests.
- Randomness: 32-bit LCG. State is an integer in `[0, 2^32)`, initialised to
  `seed % 2^32`. Each draw does
  `state = (1664525 * state + 1013904223) % 4294967296` and returns
  `state / 4294967296` as the uniform value in `[0, 1)`. `scratch.random` follows the
  Scratch VM algorithm exactly (integer inputs → inclusive integer, otherwise float in
  `[low, high)`). The reference harness replaces `Math.random` with the same LCG so
  random sequences match across runtimes.

### 4.1 Trace format

`trace` is an array of target snapshots plus global fields:

```json
{"frame":3,
 "targets":[
   {"name":"Stage","clone":false,"x":0,"y":0,"direction":90,"size":100,
    "visible":true,"costume":1,"volume":100,"effects":{},
    "variables":{"score":5},"lists":{"items":["a",1]},
    "say":null,"pen_down":false},
   {"name":"Sprite1","clone":false,"x":10,"y":-20,"direction":90,"size":100,
    "visible":true,"costume":1,"volume":100,"effects":{},
    "variables":{"local":1},"lists":{},"say":"hi","pen_down":true}],
 "timer":1.0,"answer":"","mouse":{"x":0,"y":0,"down":false},
 "clones":0,"pen":[{"x1":0,"y1":0,"x2":10,"y2":0,"color":16711680,"size":1}]}
```

Targets are ordered: stage first, then original sprites by `layer_order` ascending,
then clones in creation order. Values keep JSON types (number/string/boolean).

Required per-target fields for cross-runtime comparison: `name`, `clone`, `x`, `y`,
`direction`, `size`, `visible`, `costume`, `variables`, `lists`. Optional fields
(`volume`, `effects`, `say`, `pen_down`, `pen`) are compared when both traces contain
them and skipped otherwise; the Scratch VM reference exposes no pen geometry or
renderer bubble text, so those stay Lua-side. Global `timer`, `answer`, `mouse` and
`clones` are compared when present. Producers must emit all required fields and use
`null` (not omission) for an empty say bubble.

Optional global fields `monitors`, `question` and `question_in_bubble` carry the
on-stage UI state. `monitors` is an array of monitor snapshots with `id`, `opcode`,
`label`, `sprite_name`, `mode`, `category`, `x`, `y`, `has_position`, `visible`,
`width`, `height`, `slider_min`, `slider_max`, `is_discrete`, `value` and `items`;
`question` is the pending ask prompt or `null`; `question_in_bubble` is `true` when
the prompt is shown in the asking sprite's say bubble instead of the ask box label.
They are compared when both traces contain them and skipped otherwise. The binary
trace format (`.s2ltrace`, version 2) stores the same fields; version 1 files still
read with no monitors and no pending question.

Costumes may carry optional `w` and `h` fields giving the costume's logical stage-unit
size (SVG width/height divided by `resolution` for bitmaps). The runtime uses them for
edge collision and bounce; the decompiler emits them when it can derive them, the
reverse compiler ignores them.

## 5. Reverse compiler (`compile`) dialect

`src/lua/compile.lua` statically compiles one Lua project file. The source may be
the canonical output of `decompile` or hand-written native Lua using the `scratch` library.
It must accept:

- Everything in section 3, including native `if`/`elseif`/`else`, native loops,
  native array access, sprite properties/methods and native operators.
- Legacy helper spellings for compatibility: `scratch.set/get/change`,
  `scratch.list_*`, `scratch.repeat_/forever/repeat_until/wait_until/while_/for_each`,
  `scratch.call`, `scratch.if_/if_else`, and projections such as
  `scratch.move(self, n)`. These compile to the same blocks as the native forms.
- Procedure keys that are not identifiers (`procedures["jump %s"] = {...}`).
- Lua comments, long strings, escapes, hex numbers, negative numbers, `true`/`false`,
  `nil` (compiled to `""` in a Scratch value position).
- Native Lua constructs from section 3.6:
  - `local` variables (with or without an initializer) become uniquely named Scratch
    variables (`x$1`, `x$2`, ...) and are lexically scoped, so a `local` in a nested
    block or function shadows an outer binding. Locals inside a recursive procedure
    are not re-entrant.
  - Numeric tables (`local t = {1, 2, 3}`) become hidden Scratch lists. Static field
    tables (`{x=1, y=2}`) become a hidden list of field values with constant slots.
    Nested tables are supported up to depth 2 by allocating one list per statically
    known field path; anything deeper is an error.
  - `table.insert(t, v)`, `table.insert(t, i, v)`, `table.remove(t[, i])`,
    `table.concat(t, " ")`, `#t`, `ipairs(t)` and numeric `for` over `t` lower to
    list blocks and loops. `table.concat` requires the single-space separator `" "`;
    `pairs` is an error.
  - Numeric `for i = a, b [, step]`, `while`, `repeat ... until` and `break` lower to
    the equivalent block structure. `break` is implemented with a hidden stop flag
    and exits the innermost loop; `break` outside a loop is an error. The break
    iteration still yields at the end of the Scratch loop, so code after the loop
    resumes one frame later than in the Lua runtime; values are unaffected. A Lua
    `repeat ... until` is a do-while and is lowered by duplicating its body once
    (`body; while not cond do body end`), matching its semantics; Scratch has no
    native do-while block.
  - Nested void functions (`local function f(...) ... end`) are inlined at their call
    sites; they may take parameters and mutate variables/lists, but must not return a
    value, recurse, or escape the script that defines them. A closure that escapes its
    defining script is an error.
  - `math.random(a, b)` lowers to `operator_random`; `math.random(n)` lowers to
    `operator_random(1, n)`; `math.random()` with no arguments is an error.
    `scratch.not_(value)` lowers to `operator_not`. `scratch.unsupported(opcode, ...)`
    and `scratch.noop(opcode)` are no-ops when the opcode is a literal string and
    errors otherwise.
  - `print(...)` is an error; use `self:say(...)` or `scratch.debug(...)`.
- `return` with no value at the end of a procedure/script is ignored. Early bare
  `return` compiles to `control_stop "this script"`: at script top level it ends the
  script, and inside a procedure it stops the custom block and returns to the caller,
  matching Lua's early return. Early return from a nested function is an error.
  Returning a value is an error.

Unsupported constructs are hard errors naming the file, line and construct.
Unknown `scratch.*` calls are errors listing the supported names. The compiler must
never silently change meaning.

### 5.1 Output fidelity requirements

- Variables/lists keep names; IDs are freshly generated (`var_<n>`, `list_<n>`).
  Hidden lowering variables/lists use a `$` suffix (`x$1`, `cfg.player$2`, ...).
- Broadcasts are collected from hats/calls into `stage.broadcasts`.
- Block IDs are `b00000001`, `b00000002`, …; hats are top-level with editor
  positions.
- Menu inputs use shadow menu blocks where the Scratch VM expects a dropdown
  (`motion_goto_menu`, `looks_costume`, `sensing_keyoptions`, …), with literal values
  mirrored in `fields`.
- Custom blocks: `procedures_definition` hat + `procedures_prototype` shadow with
  mutation fields (`proccode`, `argumentids`, `argumentnames`, `argumentdefaults`,
  `argumenttypes`, `warp`), and calls with matching mutations.
- `math.random` lowers to `operator_random`; `scratch.not_` lowers to `operator_not`;
  `scratch.unsupported`/`scratch.noop` emit no block (the opcode must be a literal).
- Costumes/sounds reference assets copied into the `.sb3` archive under their
  `md5ext` names; missing assets get generated valid placeholders (1×1 SVG
  backdrop/costume, 44-byte silent WAV) so the project loads in Scratch.
- Output is a valid `.sb3` accepted by `scratch-vm`'s validator and by scratch.mit.edu.

### 5.2 Object-oriented Lua (`scratch.oo`)

The Lua runtime provides a small class library usable in native style:

```lua
local Vec = scratch.oo.class("Vec", {
  init = function(self, x, y) self.x = x; self.y = y end,
  add = function(self, other)
    return Vec.new(self.x + other.x, self.y + other.y)
  end,
})
local v = Vec.new(1, 2)
v.x = v.x + 1
local w = v:add(Vec.new(3, 4))
```

`scratch.oo.class(name, methods)` creates a class table with `new(...)` and
`extend(name, methods)`; `scratch.oo.instanceof(object, class)` walks the
inheritance chain. Classes are ordinary metatables and the full Lua language
works in the runtime.

`compile` does not lower `scratch.oo` classes, instances or method calls to
Scratch blocks. A project that uses `scratch.oo` is a compile error; the
library is runtime-only (see `examples/oo_demo.lua`).

### 5.3 Optimisation pipeline (O3)

Both directions run an optimisation pipeline, exposed as `-O0`..`-O3` (default O3).
The passes are semantics-preserving with respect to Scratch's frame timing unless
marked otherwise. The decompiler's IR passes include:

1. constant folding and algebraic simplification of operator blocks;
2. constant-condition branch elimination and unreachable-code removal;
3. empty block/loop removal and redundant broadcast merging;
4. common-subexpression elimination for pure reporters;
5. loop-invariant code motion into Lua locals (safe only for pure expressions);
6. dead variable/list elimination, respecting cross-target `sensing_of` reads;
7. single-use, non-recursive procedure inlining with a compensating yield;
8. nested constant-repeat collapse and strength reduction of counter updates;
9. list-pattern recognition (`delete all` + add loop, index searches) into native
   table operations;
10. vectorisation of computation-only loops: a loop whose body only updates variables
    and lists (no motion/looks/sound/pen/sensing/wait/broadcast/clone) is emitted as a
    single native Lua `for` loop without per-iteration yields, matching Scratch's
    redraw-free fast path; this pass is enabled at `-O3` and is timing-changing by
    design, so `-O2` keeps per-iteration yields;
11. copy propagation and redundant temporary elimination in generated Lua.

The reverse compiler applies the dual passes on the Lua AST before block generation:
constant folding, dead code elimination, local inlining, loop simplification,
`set x` + `change x` merging, `if true/false` elimination, empty-script removal, and
duplicate broadcast de-duplication. `-O0` emits a direct one-to-one translation.

The pipeline records what it did behind `--stats` (counts per pass) and
`--explain` (per-script decisions), so optimisation can be audited.

## 6. C interpreter (`slc`)

`slc` is a single C11 binary with no runtime dependencies.

```
slc run main.lua [--frames N] [--seed S] [--trace FILE] [--realtime] [--quiet]
slc exec script.lua [args...]
slc check file.lua
slc repl
slc version
```

- Implements Lua 5.4 semantics for the subset used by the stdlib and canonical
  projects, and in practice: closures/upvalues, varargs, multiple returns, tables,
  metatables (`__index`, `__newindex`, `__call`, `__tostring`, `__len`, `__eq`,
  `__lt`, `__le`, arithmetic/concat metamethods), `coroutine.*`, `pcall`/`error`,
  `string` (including Lua patterns), `table`, `math`, `os`, `io` (basic file I/O),
  `require`/`package.path`, `loadfile`/`dofile`, `arg`.
- Tree-walking or bytecode execution are both acceptable; the observable contract is
  stock Lua 5.4 for the supported subset. Unsupported standard-library corners must
  raise a clear `"not supported"` Lua error, never crash.
- Windows (MinGW and MSVC) and Linux builds. `make` (or `mingw32-make`) produces
  `bin/slc`.
- Virtual clock: one `run` frame = `1000/fps` ms; initial time 0. `--realtime` sleeps
  to wall clock instead.
- `slc run` only executes `main.lua`; the project's `main.lua` and the Lua stdlib
  produce trace output. `slc run --frames N --trace FILE --seed S` sets the
  environment variables `S2L_FRAMES`, `S2L_TRACE`, `S2L_SEED` before loading the
  script (exactly as a shell would for `lua main.lua`), so the same `main.lua` works
  on both interpreters. Trace lines are compact JSON, one per frame, matching section
  4.1; the stdlib JSON-escapes strings.

## 7. Verification (normative)

`tests/` must provide:

1. **Reference Scratch execution**: `node tests/harness/run_sb3.js project.sb3 --frames N
   --trace out.jsonl` loads a project in scratch-vm, installs a deterministic
   `Date.now` virtual clock, seeds `Math.random` with an LCG matching the Lua PRNG,
   steps `runtime._step()` N times, and writes the section 4.1 trace.
2. **Differential sb3 vs Lua**: for every fixture, compare reference and Lua traces
   field-by-field (numbers with 1e-6 tolerance, strings exact; optional fields per
   section 4.1 are skipped when a producer does not emit them).
3. **Round-trip**: `sb3 → Lua → sb3` re-run in scratch-vm, traces equal to original.
   Also `Lua → sb3 → Lua` textual-normalized equality for canonical fixtures.
4. **C interpreter**: run the Lua conformance suite on stock Lua 5.4 and `slc`,
   compare stdout/status; then run every fixture through `slc` and compare traces
   with stock Lua.
5. **CLI smoke tests**: `bin/s2l decompile` on fixtures.
6. CI: Lua 5.4 built from source, gcc build of `s2l` and `slc`, the Lua conformance
   suite, and the Lua differential harness.

Fixtures are committed deterministically under `tests/fixtures/generated/` with
SHA-256 checksums in `tests/fixtures/checksums.txt` and cover: motion, looks, sound
timing, events, broadcasts, clones, control loops, custom blocks (warp on/off,
recursion), sensing (timer, mouse, keyboard, of), operators (`random`, mathop,
comparisons), variables, lists, pen, multiple sprites, layer order, and same-name
global/local variables.

## 8. Non-goals

- Pixel-perfect costume rendering, SVG/PNG rasterization, audio output.
- Scratch extensions other than pen (music, video, TTS, hardware). Projects using
  them decompile to `scratch.unsupported("opcode")` statements that no-op at runtime;
  `compile` accepts a literal opcode as a no-op and rejects a dynamic one.
- Compiling `scratch.oo` classes and instances to Scratch blocks (the library is
  runtime-only; see section 5.2).
- Restoring original block IDs, comment positions, or monitor layout exactly.
