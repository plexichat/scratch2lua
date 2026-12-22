-- scratch.util -- scalar maths, easing, angles, colour packing and a
-- deterministic PRNG.
--
-- Everything here is pure: functions take numbers and return numbers, and no
-- argument is ever mutated.  Angles are degrees in Scratch's convention
-- (0 points up, 90 points right, growing clockwise) unless a name says
-- otherwise.  Colours come in two shapes:
--
--   pen colour   0xRRGGBB as a decimal, what t:set_pen_color takes
--   pixel        r * 16777216 + g * 65536 + b * 256 + a, what scratch.assets
--                packs and what scratch.mesh stores in its colour buffer
--
-- The PRNG is the SPEC 4 32-bit LCG, the same stream the runtime uses for
-- Scratch's random blocks, so a project can reproduce a sequence exactly.
--
-- No bitwise operators, string.pack, utf8 or goto are used.

local util = {}

local HUGE = math.huge

local function atan2(y, x)
  if math.atan2 ~= nil then
    return math.atan2(y, x)
  end
  return math.atan(y, x)
end

local function number(value, default)
  value = tonumber(value)
  if value == nil then
    return default or 0
  end
  return value
end

local function channel(value)
  value = number(value)
  if value ~= value then
    return 0
  end
  value = math.floor(value + 0.5)
  if value < 0 then
    return 0
  elseif value > 255 then
    return 255
  end
  return value
end

-- Numbers --------------------------------------------------------------------

-- Clamp a number to [low, high].  A nil bound is unbounded, and a reversed
-- pair is swapped so clamp(5, 10, 0) is 5.
function util.clamp(value, low, high)
  value = number(value)
  if low ~= nil and high ~= nil and low > high then
    low, high = high, low
  end
  if low ~= nil and value < low then
    return low
  end
  if high ~= nil and value > high then
    return high
  end
  return value
end

-- Linear interpolation; t is not clamped, so t outside 0..1 extrapolates.
function util.lerp(a, b, t)
  a = number(a)
  b = number(b)
  return a + (b - a) * number(t)
end

-- Where value sits between a and b, as 0..1.  A zero-width range returns 0
-- rather than dividing by zero.
function util.inverse_lerp(a, b, value)
  a = number(a)
  b = number(b)
  if a == b then
    return 0
  end
  return (number(value) - a) / (b - a)
end

-- Map a value from one range to another without clamping.
function util.map_range(value, in_min, in_max, out_min, out_max)
  return util.lerp(out_min, out_max, util.inverse_lerp(in_min, in_max, value))
end

-- Map a value from one range to another, clamped to the output range.  The
-- clamp follows the direction of the output range, so a reversed output
-- (out_min > out_max) still clamps to its own ends.
function util.map_range_clamped(value, in_min, in_max, out_min, out_max)
  local t = util.clamp(util.inverse_lerp(in_min, in_max, value), 0, 1)
  return util.lerp(out_min, out_max, t)
end

-- -1, 0 or 1; NaN is 0.
function util.sign(value)
  value = number(value)
  if value ~= value or value == 0 then
    return 0
  elseif value < 0 then
    return -1
  end
  return 1
end

-- Scratch's rounding: halves go up, so round(-0.5) is 0 and round(0.5) is 1.
function util.round(value)
  value = number(value)
  if value ~= value or value == HUGE or value == -HUGE then
    return value
  end
  return math.floor(value + 0.5)
end

-- The fractional part, always in [0, 1) even for negative inputs.
function util.fract(value)
  value = number(value)
  return value - math.floor(value)
end

-- Move value toward target by at most step, never overshooting.
function util.approach(value, target, step)
  value = number(value)
  target = number(target)
  step = math.abs(number(step))
  if value < target then
    return math.min(value + step, target)
  elseif value > target then
    return math.max(value - step, target)
  end
  return value
end

-- Hermite smoothstep: 0 below 0, 1 above 1, zero slope at both ends.
function util.smoothstep(t)
  t = util.clamp(t, 0, 1)
  return t * t * (3 - 2 * t)
end

-- Ken Perlin's smootherstep: zero first and second derivative at both ends.
function util.smootherstep(t)
  t = util.clamp(t, 0, 1)
  return t * t * t * (t * (t * 6 - 15) + 10)
end

-- Easing ---------------------------------------------------------------------

-- Each function maps 0..1 to 0..1 with f(0) == 0 and f(1) == 1.  Values
-- outside 0..1 extrapolate; clamp first if that matters.
local easing = {}

function easing.linear(t)
  return t
end

function easing.in_quad(t)
  return t * t
end

function easing.out_quad(t)
  local u = 1 - t
  return 1 - u * u
end

function easing.in_out_quad(t)
  if t < 0.5 then
    return 2 * t * t
  end
  local u = 1 - t
  return 1 - 2 * u * u
end

function easing.in_cubic(t)
  return t * t * t
end

function easing.out_cubic(t)
  local u = 1 - t
  return 1 - u * u * u
end

function easing.in_out_cubic(t)
  if t < 0.5 then
    return 4 * t * t * t
  end
  local u = 1 - t
  return 1 - 4 * u * u * u
end

function easing.in_quart(t)
  return t * t * t * t
end

function easing.out_quart(t)
  local u = 1 - t
  return 1 - u * u * u * u
end

function easing.in_out_quart(t)
  if t < 0.5 then
    return 8 * t * t * t * t
  end
  local u = 1 - t
  return 1 - 8 * u * u * u * u
end

function easing.in_sine(t)
  return 1 - math.cos(t * math.pi / 2)
end

function easing.out_sine(t)
  return math.sin(t * math.pi / 2)
end

function easing.in_out_sine(t)
  return -(math.cos(math.pi * t) - 1) / 2
end

function easing.in_expo(t)
  if t <= 0 then
    return 0
  end
  return 2 ^ (10 * t - 10)
end

function easing.out_expo(t)
  if t >= 1 then
    return 1
  end
  return 1 - 2 ^ (-10 * t)
end

function easing.in_out_expo(t)
  if t <= 0 then
    return 0
  elseif t >= 1 then
    return 1
  end
  if t < 0.5 then
    return 2 ^ (20 * t - 10) / 2
  end
  return (2 - 2 ^ (10 - 20 * t)) / 2
end

function easing.in_circ(t)
  return 1 - math.sqrt(math.max(0, 1 - t * t))
end

function easing.out_circ(t)
  local u = 1 - t
  return math.sqrt(math.max(0, 1 - u * u))
end

function easing.in_out_circ(t)
  if t < 0.5 then
    return (1 - math.sqrt(math.max(0, 1 - 4 * t * t))) / 2
  end
  local u = 2 - 2 * t
  return (math.sqrt(math.max(0, 1 - u * u)) + 1) / 2
end

local BACK = 1.70158

function easing.in_back(t)
  local c = BACK + 1
  return c * t * t * t - BACK * t * t
end

function easing.out_back(t)
  local c = BACK + 1
  local u = t - 1
  return 1 + c * u * u * u + BACK * u * u
end

function easing.in_out_back(t)
  local c = BACK * 1.525
  if t < 0.5 then
    local u = 2 * t
    return (u * u * ((c + 1) * u - c)) / 2
  end
  local u = 2 * t - 2
  return (u * u * ((c + 1) * u + c) + 2) / 2
end

local ELASTIC = 2 * math.pi / 3

function easing.in_elastic(t)
  if t <= 0 then
    return 0
  elseif t >= 1 then
    return 1
  end
  return -(2 ^ (10 * t - 10)) * math.sin((10 * t - 10.75) * ELASTIC)
end

function easing.out_elastic(t)
  if t <= 0 then
    return 0
  elseif t >= 1 then
    return 1
  end
  return 2 ^ (-10 * t) * math.sin((10 * t - 0.75) * ELASTIC) + 1
end

function easing.in_out_elastic(t)
  if t <= 0 then
    return 0
  elseif t >= 1 then
    return 1
  end
  local c = 2 * math.pi / 4.5
  if t < 0.5 then
    return -(2 ^ (20 * t - 10) * math.sin((20 * t - 11.125) * c)) / 2
  end
  return (2 ^ (-20 * t + 10) * math.sin((20 * t - 11.125) * c)) / 2 + 1
end

local BOUNCE_N = 7.5625
local BOUNCE_D = 2.75

local function bounce_out(t)
  if t < 1 / BOUNCE_D then
    return BOUNCE_N * t * t
  elseif t < 2 / BOUNCE_D then
    local u = t - 1.5 / BOUNCE_D
    return BOUNCE_N * u * u + 0.75
  elseif t < 2.5 / BOUNCE_D then
    local u = t - 2.25 / BOUNCE_D
    return BOUNCE_N * u * u + 0.9375
  end
  local u = t - 2.625 / BOUNCE_D
  return BOUNCE_N * u * u + 0.984375
end

function easing.out_bounce(t)
  return bounce_out(t)
end

function easing.in_bounce(t)
  return 1 - bounce_out(1 - t)
end

function easing.in_out_bounce(t)
  if t < 0.5 then
    return (1 - bounce_out(1 - 2 * t)) / 2
  end
  return (1 + bounce_out(2 * t - 1)) / 2
end

util.easing = easing

-- Look an easing function up by name; an unknown name falls back to linear so
-- a typo cannot crash a running project.
function util.ease(name, t)
  local fn = easing[name]
  if fn == nil then
    return number(t)
  end
  return fn(number(t))
end

-- Angles ---------------------------------------------------------------------

local DEG = math.pi / 180

function util.deg(radians)
  return number(radians) / DEG
end

function util.rad(degrees)
  return number(degrees) * DEG
end

-- Wrap an angle into (-180, 180], the range Scratch reports directions in.
function util.wrap_angle(degrees)
  local value = number(degrees) % 360
  if value > 180 then
    value = value - 360
  end
  return value
end

-- Wrap an angle into [0, 360).
function util.wrap_angle_360(degrees)
  return number(degrees) % 360
end

-- Shortest signed turn from one angle to another, in (-180, 180].
function util.angle_delta(from, to)
  return util.wrap_angle(number(to) - number(from))
end

-- Interpolate between two angles the short way round.
function util.angle_lerp(from, to, t)
  from = number(from)
  return util.wrap_angle(from + util.angle_delta(from, to) * number(t))
end

-- Scratch direction that points along (dx, dy): 0 is up, 90 is right.
function util.direction_of(dx, dy)
  dx = number(dx)
  dy = number(dy)
  if dx == 0 and dy == 0 then
    return 90
  end
  return util.wrap_angle(90 - atan2(dy, dx) / DEG)
end

-- Unit vector for a Scratch direction, scaled by length.
function util.vector_of(direction, length)
  local radians = number(direction) * DEG
  length = number(length, 1)
  return math.sin(radians) * length, math.cos(radians) * length
end

-- Colours --------------------------------------------------------------------

-- Pack 0..255 channels into a pen colour (0xRRGGBB).  Channels are rounded
-- and clamped, so out-of-range input cannot produce a negative colour.
function util.rgb(r, g, b)
  return channel(r) * 65536 + channel(g) * 256 + channel(b)
end

-- Pack 0..255 channels into an assets-style pixel (r g b a, alpha low byte).
function util.rgba(r, g, b, a)
  return util.rgb(r, g, b) * 256 + channel(a)
end

function util.unpack_rgb(color)
  color = math.floor(number(color)) % 16777216
  return math.floor(color / 65536) % 256,
         math.floor(color / 256) % 256,
         color % 256
end

function util.unpack_rgba(pixel)
  pixel = math.floor(number(pixel)) % 4294967296
  return math.floor(pixel / 16777216) % 256,
         math.floor(pixel / 65536) % 256,
         math.floor(pixel / 256) % 256,
         pixel % 256
end

-- Drop the alpha byte of a packed pixel to get a pen colour.
function util.pixel_to_pen(pixel)
  return math.floor(number(pixel) / 256) % 16777216
end

-- Add an opaque alpha byte to a pen colour to get a packed pixel.
function util.pen_to_pixel(color)
  return (math.floor(number(color)) % 16777216) * 256 + 255
end

-- Parse "#rrggbb", "rrggbb", "#rgb" or "rgb" into a pen colour.  Returns
-- nil plus a message for anything else, matching the loader convention.
function util.hex_color(text)
  if type(text) == "number" then
    return math.floor(text) % 16777216
  end
  if type(text) ~= "string" then
    return nil, "util: colour must be a string or a number"
  end
  local digits = text:match("^%s*#?(%x+)%s*$")
  if digits == nil then
    return nil, "util: '" .. text .. "' is not a hex colour"
  end
  if #digits == 3 then
    digits = digits:sub(1, 1):rep(2) .. digits:sub(2, 2):rep(2)
        .. digits:sub(3, 3):rep(2)
  elseif #digits ~= 6 then
    return nil, "util: '" .. text .. "' must have 3 or 6 hex digits"
  end
  return tonumber(digits, 16)
end

-- Format a pen colour as "#rrggbb".
function util.to_hex(color)
  local r, g, b = util.unpack_rgb(color)
  return string.format("#%02x%02x%02x", r, g, b)
end

-- Mix two packed pixels channel by channel; t is clamped to 0..1.
function util.mix_color(a, b, t)
  t = util.clamp(t, 0, 1)
  local ar, ag, ab, aa = util.unpack_rgba(a)
  local br, bg, bb, ba = util.unpack_rgba(b)
  return util.rgba(ar + (br - ar) * t, ag + (bg - ag) * t,
                   ab + (bb - ab) * t, aa + (ba - aa) * t)
end

-- Scale the colour channels of a packed pixel by 1 + amount, keeping alpha.
-- amount = -0.5 halves the brightness, 0.5 brightens by half.
function util.shade_color(pixel, amount)
  local r, g, b, a = util.unpack_rgba(pixel)
  local scale = 1 + number(amount)
  return util.rgba(r * scale, g * scale, b * scale, a)
end

-- Deterministic PRNG ---------------------------------------------------------

local Prng = {}
Prng.__index = Prng

-- Normalise any finite number to a 32-bit LCG state, the way the runtime
-- normalises a run seed.
function util.seed(value)
  if value == nil then
    return 0
  end
  if type(value) ~= "number" or value ~= value or value == HUGE
      or value == -HUGE then
    return 0
  end
  local state = math.floor(value) % 4294967296
  if state < 0 then
    state = state + 4294967296
  end
  return state
end

-- A generator object.  The stream is the SPEC 4 LCG:
--   state = (1664525 * state + 1013904223) mod 2^32
--   unit  = state / 2^32
function util.prng(seed)
  return setmetatable({ state = util.seed(seed) }, Prng)
end

function Prng:reset(seed)
  self.state = util.seed(seed)
  return self
end

function Prng:next()
  self.state = (1664525 * self.state + 1013904223) % 4294967296
  return self.state / 4294967296
end

-- A float in [low, high).
function Prng:float(low, high)
  low = number(low, 0)
  high = number(high, 1)
  return low + (high - low) * self:next()
end

-- An integer in [low, high], both ends included.
function Prng:int(low, high)
  low = util.round(number(low, 0))
  high = util.round(number(high, 0))
  if low > high then
    low, high = high, low
  end
  if low == high then
    return low
  end
  return low + math.floor(self:next() * (high - low + 1))
end

-- True with probability p.
function Prng:chance(p)
  return self:next() < number(p)
end

-- A uniformly chosen element of a 1-based array.
function Prng:pick(list)
  local count = #list
  if count == 0 then
    return nil
  end
  return list[self:int(1, count)]
end

-- A shuffled copy of a 1-based array; the argument is left alone.
function Prng:shuffle(list)
  local copy = {}
  for i = 1, #list do
    copy[i] = list[i]
  end
  for i = #copy, 2, -1 do
    local j = self:int(1, i)
    copy[i], copy[j] = copy[j], copy[i]
  end
  return copy
end

util.Prng = Prng

return util
