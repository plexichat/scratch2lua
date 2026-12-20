# scratch stdlib extensions

Optional, dependency-free Lua 5.4 utilities that sit beside the Scratch runtime.
They do not require `scratch` itself, so they cannot create a require cycle:

```lua
local font   = require("scratch.font")
local pen    = require("scratch.pen")
local assets = require("scratch.assets")
local vec    = require("scratch.vec")
```

`pen` requires `scratch.font`; the others are self-contained. Add `stdlib/?.lua`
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
- `test_assets.lua` - RGBA/RGB/palette/sub-byte/16-bit PNG fixtures, malformed
  and corrupt PNGs, sampling, WAV and SVG metadata.
- `test_perf.lua` - 2000 glyphs / 16,000 strokes under one second.

`tests/stdlib_ext/make_fixtures.py` regenerates the binary fixtures with
Python's `zlib` and `wave` modules. The generated files are committed, so the
Lua tests do not need Python.
