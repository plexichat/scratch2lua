-- Tests for scratch.util.

local util = require("scratch.util")

local function near(h, actual, expected, label)
  h.near(actual, expected, 0.000001, label)
end

return function(h)
  h.group("util: numbers")
  h.eq(util.clamp(5, 0, 3), 3, "clamp above")
  h.eq(util.clamp(-5, 0, 3), 0, "clamp below")
  h.eq(util.clamp(2, 0, 3), 2, "clamp inside")
  h.eq(util.clamp(5, 3, 0), 3, "clamp swaps reversed bounds")
  h.eq(util.clamp(-9, nil, 0), -9, "clamp unbounded low")
  h.eq(util.clamp(9, 0, nil), 9, "clamp unbounded high")
  h.eq(util.lerp(0, 10, 0.25), 2.5, "lerp")
  h.eq(util.lerp(10, 0, 0.5), 5, "lerp reversed")
  h.eq(util.lerp(0, 10, 2), 20, "lerp extrapolates")
  h.eq(util.inverse_lerp(0, 10, 2.5), 0.25, "inverse lerp")
  h.eq(util.inverse_lerp(4, 4, 9), 0, "inverse lerp zero width")
  h.eq(util.map_range(5, 0, 10, 0, 100), 50, "map range")
  h.eq(util.map_range(-5, 0, 10, 0, 100), -50, "map range unclamped")
  h.eq(util.map_range_clamped(-5, 0, 10, 0, 100), 0, "map range clamped low")
  h.eq(util.map_range_clamped(15, 0, 10, 0, 100), 100, "map range clamped high")
  h.eq(util.map_range_clamped(5, 0, 10, 100, 0), 50, "map range reversed output")
  h.eq(util.sign(-3), -1, "sign negative")
  h.eq(util.sign(0), 0, "sign zero")
  h.eq(util.sign(3), 1, "sign positive")
  h.eq(util.sign(0 / 0), 0, "sign NaN")
  h.eq(util.round(0.5), 1, "round half up")
  h.eq(util.round(-0.5), 0, "round negative half up")
  h.eq(util.round(2.4), 2, "round down")
  h.eq(util.fract(2.25), 0.25, "fract")
  near(h, util.fract(-0.25), 0.75, "fract negative")
  h.eq(util.approach(0, 10, 3), 3, "approach up")
  h.eq(util.approach(0, 10, 30), 10, "approach does not overshoot")
  h.eq(util.approach(10, 0, 3), 7, "approach down")
  h.eq(util.approach(5, 5, 3), 5, "approach at target")
  h.eq(util.smoothstep(0), 0, "smoothstep 0")
  h.eq(util.smoothstep(1), 1, "smoothstep 1")
  h.eq(util.smoothstep(0.5), 0.5, "smoothstep midpoint")
  h.eq(util.smoothstep(-1), 0, "smoothstep clamps low")
  h.eq(util.smootherstep(0.5), 0.5, "smootherstep midpoint")
  h.eq(util.smootherstep(1), 1, "smootherstep 1")

  h.group("util: easing")
  local names = {}
  for name in pairs(util.easing) do
    names[#names + 1] = name
  end
  table.sort(names)
  h.ok(#names >= 25, "the easing table is populated")
  for _, name in ipairs(names) do
    local fn = util.easing[name]
    near(h, fn(0), 0, name .. " starts at 0")
    near(h, fn(1), 1, name .. " ends at 1")
    near(h, fn(0.5), util.ease(name, 0.5), name .. " ease lookup")
  end
  h.eq(util.ease("nope", 0.25), 0.25, "unknown easing falls back to linear")
  h.eq(util.ease("linear", 0.25), 0.25, "linear")
  h.eq(util.ease("in_quad", 0.5), 0.25, "in quad")
  h.eq(util.ease("out_quad", 0.5), 0.75, "out quad")
  h.eq(util.ease("in_out_quad", 0.5), 0.5, "in out quad midpoint")
  h.eq(util.ease("in_out_circ", 0.5), 0.5, "in out circ midpoint")
  h.eq(util.ease("in_out_circ", 1), 1, "in out circ end")
  h.ok(util.ease("in_cubic", 0.25) < 0.25, "in cubic starts slow")
  h.ok(util.ease("out_cubic", 0.25) > 0.25, "out cubic starts fast")
  h.ok(util.ease("in_back", 0.1) < 0, "in back undershoots")
  h.ok(util.ease("out_back", 0.9) > 1, "out back overshoots")
  h.ok(util.ease("out_bounce", 0.8) < 1, "out bounce dips")

  h.group("util: angles")
  h.eq(util.wrap_angle(0), 0, "wrap 0")
  h.eq(util.wrap_angle(180), 180, "wrap 180")
  h.eq(util.wrap_angle(-180), 180, "wrap -180")
  h.eq(util.wrap_angle(270), -90, "wrap 270")
  h.eq(util.wrap_angle(-270), 90, "wrap -270")
  h.eq(util.wrap_angle(540), 180, "wrap 540")
  h.eq(util.wrap_angle_360(-90), 270, "wrap 360")
  h.eq(util.wrap_angle_360(360), 0, "wrap 360 full turn")
  h.eq(util.angle_delta(170, -170), 20, "shortest turn across 180")
  h.eq(util.angle_delta(-170, 170), -20, "shortest turn the other way")
  h.eq(util.angle_delta(0, 90), 90, "quarter turn")
  h.eq(util.angle_lerp(170, -170, 0.5), 180, "angle lerp across 180")
  h.eq(util.angle_lerp(0, 90, 0.5), 45, "angle lerp")
  h.eq(util.direction_of(0, 1), 0, "direction up")
  h.eq(util.direction_of(1, 0), 90, "direction right")
  h.eq(util.direction_of(0, -1), 180, "direction down")
  h.eq(util.direction_of(-1, 0), -90, "direction left")
  h.eq(util.direction_of(0, 0), 90, "direction of nothing")
  local dx, dy = util.vector_of(0, 2)
  near(h, dx, 0, "vector up x")
  near(h, dy, 2, "vector up y")
  dx, dy = util.vector_of(90, 3)
  near(h, dx, 3, "vector right x")
  near(h, dy, 0, "vector right y")
  near(h, util.deg(math.pi), 180, "deg")
  near(h, util.rad(180), math.pi, "rad")

  h.group("util: colours")
  h.eq(util.rgb(255, 128, 0), 0xFF8000, "rgb packs")
  h.eq(util.rgb(300, -20, 0), 0xFF0000, "rgb clamps")
  h.eq(util.rgb(1.4, 1.6, 0), 0x010200, "rgb rounds")
  h.eq(util.rgba(255, 128, 0, 255), 0xFF8000 * 256 + 255, "rgba packs")
  local r, g, b = util.unpack_rgb(0xFF8000)
  h.eq(r, 255, "unpack r")
  h.eq(g, 128, "unpack g")
  h.eq(b, 0, "unpack b")
  local pr, pg, pb, pa = util.unpack_rgba(0xFF8000 * 256 + 7)
  h.eq(pr, 255, "unpack rgba r")
  h.eq(pg, 128, "unpack rgba g")
  h.eq(pb, 0, "unpack rgba b")
  h.eq(pa, 7, "unpack rgba a")
  h.eq(util.pixel_to_pen(0xFF8000 * 256 + 7), 0xFF8000, "pixel to pen")
  h.eq(util.pen_to_pixel(0xFF8000), 0xFF8000 * 256 + 255, "pen to pixel")
  h.eq(util.hex_color("#ff8000"), 0xFF8000, "hex colour")
  h.eq(util.hex_color("ff8000"), 0xFF8000, "hex colour without hash")
  h.eq(util.hex_color("#f80"), 0xFF8800, "short hex colour")
  h.eq(util.hex_color("  #FF8000  "), 0xFF8000, "hex colour with spaces")
  local value, message = util.hex_color("nope")
  h.eq(value, nil, "bad hex colour returns nil")
  h.ok(type(message) == "string", "bad hex colour explains itself")
  h.eq(util.to_hex(0xFF8000), "#ff8000", "to hex")
  h.eq(util.to_hex(util.hex_color("#0a0b0c")), "#0a0b0c", "hex round trip")
  h.eq(util.mix_color(util.rgba(0, 0, 0, 255), util.rgba(255, 255, 255, 255), 0.5),
       util.rgba(128, 128, 128, 255), "mix colour")
  h.eq(util.mix_color(util.rgba(0, 0, 0, 255), util.rgba(255, 255, 255, 255), 2),
       util.rgba(255, 255, 255, 255), "mix colour clamps")
  h.eq(util.shade_color(util.rgba(100, 100, 100, 255), -0.5),
       util.rgba(50, 50, 50, 255), "shade darker")
  h.eq(util.shade_color(util.rgba(100, 100, 100, 255), 1),
       util.rgba(200, 200, 200, 255), "shade brighter")
  h.eq(util.shade_color(util.rgba(100, 100, 100, 40), 0) % 256, 40,
       "shade keeps alpha")

  h.group("util: prng")
  h.eq(util.seed(nil), 0, "seed nil")
  h.eq(util.seed(5), 5, "seed integer")
  h.eq(util.seed(-1), 4294967295, "seed negative wraps")
  h.eq(util.seed(4294967297), 1, "seed wraps at 2^32")
  h.eq(util.seed(0 / 0), 0, "seed NaN")
  local first = util.prng(0)
  near(h, first:next(), 1013904223 / 4294967296, "SPEC 4 first value")
  local a = util.prng(12345)
  local b = util.prng(12345)
  local same = true
  for _ = 1, 20 do
    if a:next() ~= b:next() then
      same = false
    end
  end
  h.ok(same, "same seed gives the same stream")
  local c = util.prng(1)
  local d = util.prng(2)
  h.ok(c:next() ~= d:next(), "different seeds differ")
  local gen = util.prng(7)
  local in_range = true
  for _ = 1, 200 do
    local unit = gen:next()
    if unit < 0 or unit >= 1 then
      in_range = false
    end
  end
  h.ok(in_range, "unit values stay in [0, 1)")
  gen:reset(7)
  local seen = {}
  local ints_ok = true
  for _ = 1, 300 do
    local value = gen:int(1, 6)
    if value < 1 or value > 6 or value ~= math.floor(value) then
      ints_ok = false
    end
    seen[value] = true
  end
  h.ok(ints_ok, "ints stay in range")
  local distinct = 0
  for _ in pairs(seen) do
    distinct = distinct + 1
  end
  h.eq(distinct, 6, "ints cover the range")
  h.eq(gen:int(4, 4), 4, "int with equal bounds")
  h.eq(gen:int(9, 3) >= 3, true, "int swaps reversed bounds")
  local f = gen:float(2, 4)
  h.ok(f >= 2 and f < 4, "float range")
  local chances = 0
  gen:reset(99)
  for _ = 1, 1000 do
    if gen:chance(0.5) then
      chances = chances + 1
    end
  end
  h.ok(chances > 400 and chances < 600, "chance is roughly fair")
  h.eq(gen:pick({}), nil, "pick from empty")
  h.eq(gen:pick({ "only" }), "only", "pick from one")
  local list = { 1, 2, 3, 4, 5 }
  local shuffled = gen:shuffle(list)
  h.eq(#shuffled, 5, "shuffle keeps length")
  h.eq(list, { 1, 2, 3, 4, 5 }, "shuffle does not mutate")
  table.sort(shuffled)
  h.eq(shuffled, { 1, 2, 3, 4, 5 }, "shuffle is a permutation")
end
