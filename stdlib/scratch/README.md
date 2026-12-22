# scratch stdlib extensions

Optional, dependency-free Lua 5.4 utilities that sit beside the Scratch runtime.
They do not require `scratch` itself, so they cannot create a require cycle:

```lua
local font   = require("scratch.font")
local pen    = require("scratch.pen")
local assets = require("scratch.assets")
local vec    = require("scratch.vec")
local util   = require("scratch.util")
local obj    = require("scratch.obj")
local mesh   = require("scratch.mesh")
```

`pen` requires `scratch.font`, `mesh` requires `scratch.pen` and
`scratch.util`, and `util` and `obj` are self-contained. Add `stdlib/?.lua`
and `stdlib/?/init.lua` to `package.path` (the test runner does this), for
example:

```lua
package.path = "stdlib/?.lua;stdlib/?/init.lua;" .. package.path
```

All modules are portable Lua 5.4: no C modules, bitwise operators, `goto`,
`utf8`, `string.pack`, or integer-division syntax. Only `string`, `table`,
`math`, `io` and `os` basics are used.

## Target-object contract

Everything in `scratch.pen` takes the running target as its first argument, the
same `self` a script receives. Only these members are used:

| Member | Purpose |
|---|---|
| `t:pen_down()` / `t:pen_up()` | pen state |
| `t:set_pen_size(n)` | stroke width |
| `t:set_pen_color(color)` | Scratch colour value |
| `t:goto_xy(x, y)` | move the target; draws a segment while the pen is down |
| `t.x`, `t.y` | fallback when `goto_xy` is absent |

Methods may be stored directly on the target, found through a metatable, or be
plain functions in the target table. The helpers always call them with the
target as the first argument, so both shapes work:

```lua
function Target:pen_down() ... end        -- colon method
Target.pen_down = function(self) ... end  -- same function, functional call
```

When `goto_xy` is missing, positions are written with `t.x = x` and `t.y = y`.
That fallback moves one axis at a time, so a diagonal line becomes two
segments; a target that exposes `goto_xy` gets one atomic segment per stroke.

Pen helpers always leave the pen **up**. They change pen size only for filled
shapes (size 1) and text (one glyph pixel), and change colour only when the
optional colour argument is supplied. Anything else is the caller's current
pen state.

The expected runtime pen segment record is the one in `docs/SPEC.md` section 4:
`{x1, y1, x2, y2, color, size}` in stage coordinates. The helpers never inspect
the pen layer themselves.

## scratch.font

A compact 5x7 bitmap font for printable ASCII 32..126. Each glyph is seven
row masks, top row first; a mask is a 5-bit number whose leftmost pixel is bit 4
(value 16). Glyphs are separated by one blank pixel column.

Fields:

| Field | Value |
|---|---|
| `font.width` | 5 |
| `font.height` | 7 |
| `font.advance` | 6 (5 pixel columns plus 1 blank) |
| `font.first`, `font.last` | 32, 126 |
| `font.glyphs` | table keyed by byte code, read-only |
| `font.fallback` | 63 (`"?"`) |

Functions:

- `font.glyph(ch)` / `font.rows(ch)` -> the seven row masks. `ch` may be a
  one-character string or a byte code. Unknown characters, control codes and
  the empty string return the `"?"` glyph, so rendering never aborts.
- `font.pixel(ch, col, row)` -> boolean. `col` is 1..5, `row` is 1..7.
- `font.row_runs(mask)` -> array of `{first_col, last_col}` runs of set pixels.
- `font.column_runs(ch, col)` -> array of `{first_row, last_row}` vertical
  runs, the primitive `scratch.pen` uses for text strokes.
- `font.scale(size)` -> pixels per glyph pixel, `size / 7`, with a minimum of 1
  (sizes below 7 render at 7 units).
- `font.text_width(str, size)` -> width of a single line in stage units,
  excluding trailing spacing: `(#str * 6 - 1) * scale`.
- `font.text_height(size)` -> `7 * scale`.
- `font.fit(str, size, width)` -> the longest prefix whose rendered width fits
  in `width`.

Glyph tables are shared for speed; treat the returned tables as read-only.

## scratch.pen

Coordinates are stage coordinates: x grows right, y grows up. Shapes are
scanline-filled with horizontal pen runs at integer stage y values, so a
filled shape uses one stroke per covered scanline.

- `pen.line(t, x1, y1, x2, y2 [, color])` - one segment.
- `pen.triangle(t, x1, y1, x2, y2, x3, y3, filled [, color])` - three edges;
  when `filled` is true, scanline fill first, then the outline.
- `pen.circle(t, cx, cy, r, filled [, color])` - outline uses between 16 and
  512 segments (roughly two stage units per segment); filled circles use
  horizontal scanlines first. A zero radius draws a dot; a negative radius is
  treated as positive.
- `pen.polygon(t, points, filled [, color])` - `points` is a 1-based array of
  `{x, y}` pairs. The outline closes the loop; a two-point polygon draws there
  and back. Filled polygons use even-odd scanline fill.
- `pen.text(t, str, x, y, size [, align [, color]])` - see below.
- `pen.text_width(str, size)` - widest line width in stage units.
- `pen.measure(str, size)` -> `{width, height, lines, scale, line_height,
  line_gap}` for layout.
- `pen.set_style(t, size, color)` - apply a pen size and/or colour.

Text semantics:

- `size` is the height of the seven-row glyph cell in stage units. The minimum
  effective size is 7 (scale 1); `size = 70` is scale 10.
- `(x, y)` is the top of the first line's glyph cell, not the baseline; text
  extends downward in decreasing y.
- `align` is `"left"` (default), `"center"` or `"right"`; each line is anchored
  independently.
- `"\n"` starts a new line. Lines are `8 * scale` apart (seven rows plus one
  blank row), so `measure("A\nBB", 7).height == 15`.
- Text draws vertical runs of glyph pixels as pen strokes. The pen size is set
  to one glyph pixel (`scale`) so runs fill their cells without bleeding into
  the character gap.
- Characters outside 32..126 render as `"?"`. A space advances the pen but
  draws nothing.

The test suite renders 2000 glyphs as 16,000 strokes in roughly 0.1 s on the
reference interpreter.

## scratch.assets

Asset names are resolved against the current asset directory, which defaults
to `"assets"` relative to the process working directory. Absolute paths are
used as-is. Files are always opened in binary mode.

In a generated project (section 3.7 of `docs/SPEC.md`), `main.lua` may be run
from any directory. Set the directory explicitly from its base path before
loading assets:

```lua
local base = (arg and arg[0] or "main.lua"):match("^(.*[/\\])") or ""
assets.dir(base .. "assets")
```

- `assets.dir()` -> current directory; `assets.dir(path)` sets and returns it.
  An empty string sets `"."`.
- `assets.path(name)` -> resolved path without opening it.
- `assets.read(name)` -> binary string, or `nil, error`.
- `assets.exists(name)` -> boolean.

Loaders return `nil, message` rather than raising on missing or malformed
files. Messages start with `assets:` for path errors and otherwise describe the
format problem.

### PNG

- `assets.png_info(name)` -> `{w, h, bit_depth, color_type, compression,
  filter, interlace}` or `nil, error`.
- `assets.png_decode(name)` -> `{w, h, pixels, bit_depth, color_type}` or
  `nil, error`.
- `assets.png_info_bytes(data)` / `assets.png_decode_bytes(data)` - the same
  probes over a string already in memory.
- `assets.image(name)` -> `png_decode(name)` (PNG only); `nil` for other
  formats or failures.
- `assets.pack(r,g,b,a)` / `assets.unpack(pixel)` - pixel packing helpers.
- `assets.sample(image, u, v)` -> `r, g, b, a`; nearest neighbour; `u`/`v` are
  clamped to 0..1; `u = 0, v = 0` is the image's top-left pixel (PNG scanline
  order, **v grows downward**). Returns `nil, error` for a non-image.

Pixels are one integer per pixel, `r * 16777216 + g * 65536 + b * 256 + a`,
avoiding bitwise operators. Channels are 0..255.

The decoder implements zlib (stored, fixed-Huffman and dynamic-Huffman deflate
blocks, adler32 verification), PNG filters 0..4 (none, sub, up, average,
Paeth), and expands to RGBA. Supported combinations:

| Colour type | Meaning | Bit depths |
|---|---|---|
| 0 | grayscale | 1, 2, 4, 8, 16 |
| 2 | RGB | 8, 16 |
| 3 | indexed | 1, 2, 4, 8 |
| 4 | grayscale + alpha | 8, 16 |
| 6 | RGBA | 8, 16 |

`tRNS` transparency is honoured for grayscale, RGB and palette images.
Not supported: Adam7 interlacing, compression/filter methods other than 0,
and CRC validation (chunk bounds and deflate/adler integrity are checked).
Sub-byte and 16-bit samples are scaled to 0..255.

### WAV

- `assets.wav_info(name)` -> `{rate, channels, bits, samples, duration,
  format, bytes, block_align}` or `nil, error`. `samples` is the number of
  complete sample frames in the `data` chunk and `duration` is
  `samples / rate`. Only metadata is parsed; audio is not decoded.

### SVG

- `assets.svg_size(name)` -> `width, height` in pixels (two return values), or
  `nil, nil, error` on failure (so the second value is never an error string).
- Reads the `<svg>` tag's `width`/`height`; units `px`, `pt`, `pc`, `in`,
  `cm`, `mm` and `q` are converted at 96 dpi. If an attribute is missing or a
  percentage, the `viewBox` is used, deriving one missing dimension from the
  viewBox aspect ratio. Percentages without a viewBox are an error.

## scratch.vec

Small value types built from plain tables. All helpers are pure and return new
tables; arguments are never mutated.

Constructors and fields:

```lua
local v = vec.v2(1, 2)        -- {x=1, y=2}, metatable vec.Vec2
local w = vec.v3(1, 2, 3)     -- {x=1, y=2, z=3}, metatable vec.Vec3
local m = vec.mat4()          -- identity, metatable vec.Mat4
```

`vec.vec2` / `vec.vec3` are aliases. `vec.is_vec2`, `vec.is_vec3`,
`vec.is_mat4` and the metatables `vec.Vec2`, `vec.Vec3`, `vec.Mat4` are
exposed.

Vector methods and module-level equivalents:

| Method | Module function |
|---|---|
| `v:add(w)`, `v:sub(w)`, `v:mul(k)`, `v:div(k)` | `vec.add`, `vec.sub`, `vec.mul`, `vec.div` |
| `v:dot(w)` | `vec.dot` |
| `v:cross(w)` | `vec.cross` (Vec3; a 2D cross returns a scalar) |
| `v:length()` | `vec.length` |
| `v:normalize()` | `vec.normalize` (zero vectors return zero) |
| `v:lerp(w, t)` | `vec.lerp` (also lerps numbers) |
| `v:clone()`, `v:unpack()` | - |

Module-level vector functions also accept plain `{x, y[, z]}` tables and
return constructor values. `vec.mul` scales by a number or multiplies
componentwise by another vector.
`vec.clamp(value, lo, hi)` clamps a number or every component of a vector;
bounds may be numbers or vectors, and `nil` bounds are unbounded.

Matrices are **row-major** 4x4 arrays with sixteen numeric slots `m[1]..m[16]`;
points are column vectors, `p' = M * p`, so translation lives in `m[4]`, `m[8]`
and `m[12]`. Angles are radians. Matrix functions also accept plain
16-element row-major tables.

| Function | Meaning |
|---|---|
| `vec.mat4()` / `vec.identity()` | identity |
| `vec.mat4(table)` / `vec.mat4(a1..a16)` | construct / copy |
| `vec.multiply(a,b)` | `a * b` |
| `vec.translate([m,] x,y,z)` | post-multiply a translation |
| `vec.scale([m,] x[,y,z])` | post-multiply a scale; omitted components default to `x` |
| `vec.rotate_x/y/z([m,] angle)` | post-multiply a rotation |
| `vec.perspective(fovy, aspect, near, far)` | right-handed projection, camera down -Z, clip z in `[-1,1]` |
| `vec.look_at(eye, target[, up])` | view matrix, `up` defaults to `(0,1,0)` |
| `vec.transform_point([m,] p)` | transform and perspective-divide by w |
| `vec.transform_vector(m, v)` | direction transform, ignores translation |
| `vec.transpose(m)` | transpose |
| `vec.mat4_get(m,row,col)` | element access |

When the matrix argument is omitted, the functions build from identity, so
`vec.translate(1,2,3)` and `vec.rotate_z(math.pi / 2)` read naturally. The
`Mat4` metatable also carries methods: `m:translate(...)`, `m:rotate_z(...)`,
`m:transform_point(v)`, etc., all returning new matrices. `m * n` multiplies,
`m * v` transforms a point, and `==` compares all sixteen elements.

## scratch.util

Scalar maths, easing, angles, colour packing and a deterministic PRNG. Every
function is pure: arguments are never mutated and results are new values.
Angles are degrees in Scratch's convention (0 points up, 90 points right,
growing clockwise) unless a name says otherwise.

Numbers:

| Function | Meaning |
|---|---|
| `util.clamp(v, low, high)` | clamp to a range; a nil bound is unbounded and reversed bounds are swapped |
| `util.lerp(a, b, t)` | linear interpolation; `t` outside 0..1 extrapolates |
| `util.inverse_lerp(a, b, v)` | where `v` sits in `a..b`; a zero-width range gives 0 |
| `util.map_range(v, in_min, in_max, out_min, out_max)` | remap without clamping |
| `util.map_range_clamped(...)` | the same, clamped to the output range |
| `util.sign(v)` | -1, 0 or 1; NaN is 0 |
| `util.round(v)` | Scratch rounding: halves go up, so `round(-0.5)` is 0 |
| `util.fract(v)` | fractional part, always in `[0, 1)` |
| `util.approach(v, target, step)` | move toward a target without overshooting |
| `util.smoothstep(t)` / `util.smootherstep(t)` | Hermite and Perlin ramps, clamped to 0..1 |

`vec.clamp` also clamps numbers, but it lives with the vector types; `util` is
the dependency-free home for scalars.

Easing is a table of 28 functions, each mapping 0..1 to 0..1 with `f(0) == 0`
and `f(1) == 1`:

```
linear
in_quad      out_quad      in_out_quad
in_cubic     out_cubic     in_out_cubic
in_quart     out_quart     in_out_quart
in_sine      out_sine      in_out_sine
in_expo      out_expo      in_out_expo
in_circ      out_circ      in_out_circ
in_back      out_back      in_out_back
in_elastic   out_elastic   in_out_elastic
in_bounce    out_bounce    in_out_bounce
```

- `util.easing[name]` -> the function.
- `util.ease(name, t)` -> the eased value; an unknown name falls back to
  linear, so a typo cannot crash a running project.

Angles:

- `util.wrap_angle(deg)` -> `(-180, 180]`, the range Scratch reports.
- `util.wrap_angle_360(deg)` -> `[0, 360)`.
- `util.angle_delta(from, to)` -> shortest signed turn.
- `util.angle_lerp(from, to, t)` -> interpolate the short way round.
- `util.direction_of(dx, dy)` -> Scratch direction along a vector; `(0, 0)`
  gives 90.
- `util.vector_of(direction, length)` -> `dx, dy`.
- `util.deg(radians)` / `util.rad(degrees)`.

Colours come in two shapes, and the helpers keep them apart:

| Shape | Layout | Used by |
|---|---|---|
| pen colour | `0xRRGGBB` | `t:set_pen_color` |
| pixel | `r * 16777216 + g * 65536 + b * 256 + a` | `scratch.assets`, the `scratch.mesh` colour buffer |

- `util.rgb(r, g, b)` / `util.rgba(r, g, b, a)` -> pack; channels are rounded
  and clamped to 0..255.
- `util.unpack_rgb(color)` -> `r, g, b`; `util.unpack_rgba(pixel)` ->
  `r, g, b, a`.
- `util.pixel_to_pen(pixel)` / `util.pen_to_pixel(color)` -> convert between
  the two shapes.
- `util.hex_color(text)` -> pen colour from `"#rrggbb"`, `"rrggbb"`, `"#rgb"`
  or `"rgb"`, or `nil, message`.
- `util.to_hex(color)` -> `"#rrggbb"`.
- `util.mix_color(a, b, t)` -> channel-wise mix of two pixels.
- `util.shade_color(pixel, amount)` -> scale the colour channels by
  `1 + amount`, keeping alpha.

The PRNG is the SPEC 4 32-bit LCG, the same stream the runtime uses for
Scratch's random blocks:

```
state = (1664525 * state + 1013904223) mod 2^32
unit  = state / 2^32
```

- `util.prng(seed)` -> a generator; `util.seed(value)` normalises any finite
  number to a 32-bit state.
- `gen:next()` -> a unit float in `[0, 1)`.
- `gen:float(low, high)` -> `[low, high)`.
- `gen:int(low, high)` -> an integer, both ends included.
- `gen:chance(p)` -> boolean.
- `gen:pick(list)` -> an element, or nil for an empty list.
- `gen:shuffle(list)` -> a shuffled copy; the argument is left alone.
- `gen:reset(seed)` -> restart the stream.

## scratch.obj

A Wavefront OBJ parser. `obj.parse(text)` returns a plain-table model, or
`nil, message` when the text is malformed; it never raises. Messages start
with `obj:` for argument problems and otherwise name the offending line, the
same convention `scratch.assets` uses.

```lua
{
  vertices = { {x=, y=, z=}, ... },        -- 1-based, as written
  uvs      = { {u=, v=}, ... },
  normals  = { {x=, y=, z=}, ... },
  faces    = {
    { v = {1,2,3}, vt = {1,2,3}, vn = {1,2,3},
      material = "wall", object = "pod", group = "g",
      smooth = "1", line = 42 },
    ...
  },
  objects    = { {name=, first_face=, face_count=, material=}, ... },
  groups     = { ... same shape ... },
  object_map = { [name] = entry },
  group_map  = { [name] = entry },
  materials  = { "wall", ... },             -- first-use order
  material_index = { [name] = position },
  mtllib = "world.mtl",
  comments = { "Blender 5.2.0 LTS", ... },
}
```

Face indices are resolved to positive 1-based positions at parse time, so
negative (relative) indices never reach the caller. `face.vt` and `face.vn`
are present only when every corner of that face supplied one; a face that
mixes forms keeps its positions and drops the partial attribute list. Faces
may have any number of corners.

Supported keywords: `v`, `vt`, `vn`, `f`, `o`, `g`, `usemtl`, `mtllib`, `s`
and `#` comments. Line, point and free-form geometry (`l`, `p`, `vp`, `curv`,
`surf`, ...) is ignored, as are unknown keywords, so a file written by any
exporter parses. A leading UTF-8 BOM and CRLF line endings are handled.

- `obj.parse(text)` -> model, or `nil, message`.
- `obj.read(path)` -> the same over a file; `nil, message` when it cannot be
  opened.
- `obj.triangulate(face)` -> array of `{i, j, k}` index triples, fanning from
  the first corner. A quad gives two triangles, an n-gon gives `n - 2`.
- `obj.bounds(model)` -> `{min, max, center, size}`, each `{x, y, z}`, or nil
  for a model with no vertices.
- `obj.stats(model)` -> counts of vertices, uvs, normals, faces, triangles,
  objects, groups and materials.

## scratch.mesh

A textured triangle filler for pen-based projects. The renderer owns a colour
buffer and a depth buffer the size of the stage divided into square cells,
transforms vertices with a `vec.Mat4`, projects them, backface-culls, clips to
the near plane and to the stage, and fills each triangle with
perspective-correct texture sampling and a z-buffer. `present` then paints the
buffer through the same pen primitives `scratch.pen` uses, so a decompiled
project needs no renderer of its own.

```lua
local mesh = require("scratch.mesh")
local vec  = require("scratch.vec")

local r = mesh.new{ resolution = 3 }
r:set_matrix(vec.multiply(vec.perspective(1.1, 4 / 3, 0.1, 1000),
                          vec.look_at(vec.v3(0, 1, 4), vec.v3(0, 0, 0))))
r:clear()
r:draw(vertices, triangles, texture)   -- vertices {x, y, z, u, v}
r:present(self)
```

`mesh.new(options)`:

| Option | Default | Meaning |
|---|---|---|
| `width`, `height` | 480, 360 | stage size in stage units |
| `resolution` | 3 | cell size in stage units |
| `near`, `far` | 0.1, 1000 | clip planes in camera space |
| `cull` | `"back"` | `"back"`, `"front"` or `"none"` |
| `wrap` | `"repeat"` | `"repeat"` or `"clamp"` |
| `matrix` | identity | initial view-projection |

Renderer fields: `width`, `height`, `resolution`, `cols`, `rows`, `near`,
`far`, `cull`, `wrap`, `matrix`, `color`, `depth`, `stats`. `stats` counts
`triangles` filled, `culled` by the backface test, `clipped` by the near
plane and `pixels` painted since the last `clear`.

Methods:

- `r:clear()` -> drop the colour and depth buffers and reset `stats`.
- `r:clear_depth()` -> drop the depth buffer only.
- `r:set_matrix(m)` -> set the view-projection; any 16-element row-major table
  works, including a `vec.Mat4`.
- `r:project(x, y, z)` -> clip space `{x, y, z, w}`; `w` is the camera-space
  depth, so `w > 0` is in front of the camera.
- `r:to_screen(vertex)` -> `{x, y, invw, uow, vow}` in stage coordinates.
- `r:draw_triangle(a, b, c, texture, options)` -> fill one model-space
  triangle; returns the number of cells painted.
- `r:draw(vertices, triangles, texture, options)` -> fill an indexed mesh.
  `triangles` is an array of 1-based index triples; extra keys on a triangle
  (such as `material` and `object` from `mesh.from_obj`) are ignored. Also
  accepts `r:draw({vertices = , triangles = }, options)`.
- `r:present(target, options)` -> paint the buffer; returns the stroke count.
- `r:pixel(col, row)` / `r:depth_at(col, row)` -> read the buffers; `col` and
  `row` are 0-based with the origin at the stage's lower-left cell.

`options` for `draw` and `draw_triangle`: `texture`, `color` (a flat packed
pixel instead of sampling), `cull`, `wrap`.

A texture is one of:

- `{ w = , h = , pixels = { ... } }` with `assets.pack` pixels, `v` growing
  downward so `(0, 0)` is the top-left pixel, matching `scratch.assets.sample`;
- a plain 1-based array of pixels carrying `w` and `h` fields;
- a function `(u, v) -> pixel`; returning nil leaves the cell unpainted, which
  is how a caller does alpha.

`mesh.sample(texture, u, v, wrap)` exposes the sampler directly.

Rasterisation rule: a cell is painted when its lower-left corner falls inside
the triangle, and the cell grid is anchored at the stage's lower-left corner.
That is the rule the Mast 3D filler uses, so the two produce the same cells
for the same input. Depth is `1 / w`, so a larger value is nearer.

`present` merges each run of equal neighbouring pixels into one horizontal
stroke at the cell centre, so a full stage costs a few thousand strokes rather
than one per pixel. Options:

| Option | Meaning |
|---|---|
| `color` | pen colour for every painted cell (a silhouette) |
| `size` | pen size in stage units, default `resolution * 1.1` |
| `alpha` | 0..255 stroke alpha; the runtime treats 0 as opaque |

The default pen size is a tenth larger than a cell because pen caps are round,
so a size of exactly `resolution` leaves gaps at cell corners.

`mesh.from_obj(model, options)` turns a parsed OBJ model into an indexed mesh.
OBJ keeps separate index spaces for positions, texture coordinates and
normals; a filler needs one, so every face corner becomes a vertex. Faces are
fan-triangulated and carry their `material` and `object` name. `options.uv_flip
= "v"` flips `v` for files that put the origin at the bottom left. The result
is `{vertices = , triangles = , objects = }`, where `objects` is an array of
`{name, first_triangle, triangle_count}` in first-use order.

`mesh.clip_near(poly, near)` and `mesh.clip_rect(poly, x0, y0, x1, y1)` clip a
polygon against the near plane and against a rectangle; numeric fields are
interpolated at the crossings.

## Tests

From the repository root:

```sh
$HOME/.capy/work/ref/lua.exe tests/stdlib_ext/run.lua
```

The runner sets `package.path`, loads each `test_*.lua` module and prints a
pass/fail count (exit status 1 on failure). Coverage:

- `test_font.lua` - every printable glyph, runs, metrics.
- `test_pen.lua` - fake targets record pen segments; line, filled/unfilled
  triangle, circle, polygon, alignment, multiline text, property fallback,
  metatable methods and functional methods.
- `test_vec.lua` - vector operations, matrix order, rotations, camera
  matrices, determinism.
- `test_util.lua` - clamping, ranges, easing endpoints and shape, angle
  wrapping and shortest turns, colour packing and hex parsing, PRNG stream,
  range and shuffle.
- `test_obj.lua` - every face index form, quads and n-gons, negative indices,
  objects/groups/materials, CRLF and BOM, malformed input messages,
  triangulation, bounds and stats.
- `test_mesh.lua` - renderer options, texture sampling and wrapping, near and
  rectangle clipping, projection, backface culling, depth ordering,
  perspective-correct texel choice, pen presentation and OBJ glue.
- `test_assets.lua` - RGBA/RGB/palette/sub-byte/16-bit PNG fixtures, malformed
  and corrupt PNGs, sampling, WAV and SVG metadata.
- `test_perf.lua` - 2000 glyphs / 16,000 strokes under one second.

The binary fixtures are committed, so the Lua tests do not need Python.

`tests/stdlib_ext/mast3d_parity.lua` is a standalone harness, not part of the
default runner, because it needs a Mast 3D decompile (1.3 MB of model data)
that is not committed:

```sh
lua tests/stdlib_ext/mast3d_parity.lua [decompile-dir]
```

It runs the project's own `obj_loader`, `processor` and `TexturedFiller`
sprites under the real runtime, then parses and renders the same data with
`scratch.obj` and `scratch.mesh` and compares the results. It skips when the
decompile is absent.
