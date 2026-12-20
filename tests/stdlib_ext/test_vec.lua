-- Tests for scratch.vec.

local vec = require("scratch.vec")

local function near_vec(h, actual, x, y, z, label)
  h.near(actual.x, x, 0.000001, label .. " x")
  h.near(actual.y, y, 0.000001, label .. " y")
  if z ~= nil then
    h.near(actual.z, z, 0.000001, label .. " z")
  end
end

return function(h)
  h.group("vec: Vec2")
  local a = vec.v2(1, 2)
  local b = vec.v2(3, 4)
  h.eq(a.x, 1, "x")
  h.eq(a.y, 2, "y")
  h.eq(a:add(b), vec.v2(4, 6), "add")
  h.eq(b:sub(a), vec.v2(2, 2), "sub")
  h.eq(a:mul(3), vec.v2(3, 6), "mul scalar")
  h.eq(a:mul(b), vec.v2(3, 8), "mul componentwise")
  h.eq(a:div(2), vec.v2(0.5, 1), "div scalar")
  h.eq(a:dot(b), 11, "dot")
  h.near(a:length(), math.sqrt(5), 0.000001, "length")
  near_vec(h, a:normalize(), 1 / math.sqrt(5), 2 / math.sqrt(5), nil,
           "normalize")
  near_vec(h, vec.v2(0, 0):normalize(), 0, 0, nil, "zero normalize")
  h.eq(a:lerp(b, 0), vec.v2(1, 2), "lerp t=0")
  h.eq(a:lerp(b, 1), vec.v2(3, 4), "lerp t=1")
  h.eq(a:lerp(b, 0.5), vec.v2(2, 3), "lerp midpoint")
  h.eq(a, vec.v2(1, 2), "value equality")
  h.ok(a ~= b, "different vectors")
  h.eq(a, vec.v2(1, 2), "helpers do not mutate")
  h.eq(vec.add(a, b), vec.v2(4, 6), "module add")
  h.eq(vec.sub(b, a), vec.v2(2, 2), "module sub")
  h.eq(vec.mul(a, 2), vec.v2(2, 4), "module mul")
  h.eq(vec.div(b, 2), vec.v2(1.5, 2), "module div")
  h.near(vec.dot(a, b), 11, 0.000001, "module dot")
  h.near(vec.length(a), math.sqrt(5), 0.000001, "module length")
  h.near(vec.cross(a, b), -2, 0.000001, "2D cross is a scalar")
  h.eq(vec.add({ x = 1, y = 2 }, { x = 3, y = 4 }), vec.v2(4, 6),
       "plain tables accepted")
  h.near(vec.length({ x = 3, y = 4 }), 5, 0.000001, "plain table length")
  h.eq(vec.normalize({ x = 3, y = 4 }), vec.v2(0.6, 0.8),
       "plain table normalize")

  h.group("vec: Vec3")
  local x = vec.v3(1, 0, 0)
  local y = vec.v3(0, 1, 0)
  local z = vec.v3(0, 0, 1)
  h.eq(x:cross(y), z, "x cross y = z")
  h.eq(y:cross(x), vec.v3(0, 0, -1), "y cross x = -z")
  h.eq(x:dot(y), 0, "orthogonal dot")
  h.eq(vec.v3(1, 2, 3):add(vec.v3(4, 5, 6)), vec.v3(5, 7, 9), "add")
  h.eq(vec.v3(1, 2, 3):mul(2), vec.v3(2, 4, 6), "scale")
  near_vec(h, vec.v3(3, 4, 0):normalize(), 0.6, 0.8, 0, "normalize")
  h.near(vec.v3(3, 4, 12):length(), 13, 0.000001, "length")
  h.eq(vec.clamp(vec.v2(-1, 5), 0, 3), vec.v2(0, 3), "clamp vector")
  h.eq(vec.clamp(vec.v3(-1, 5, 2), vec.v3(0, 0, 0), vec.v3(3, 3, 3)),
       vec.v3(0, 3, 2), "clamp with vector bounds")
  h.eq(vec.clamp(5, 0, 3), 3, "clamp number high")
  h.eq(vec.clamp(-5, 0, nil), 0, "clamp number low")
  h.near(vec.lerp(2, 4, 0.25), 2.5, 0.000001, "lerp numbers")

  h.group("vec: Mat4 basics")
  local identity = vec.identity()
  h.eq(identity, vec.mat4(), "identity constructor")
  h.eq(vec.mat4_multiply(identity, identity), identity, "I*I=I")
  h.near(identity:get(1, 1), 1, 0.000001, "get 1,1")
  h.near(identity:get(2, 1), 0, 0.000001, "get 2,1")
  h.eq(vec.mat4({ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 }),
       identity, "constructor from table")
  h.eq(vec.mat4(1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1),
       identity, "constructor from 16 numbers")
  h.fails(function() vec.mat4(1, 2, 3) end, "bad constructor arity errors")
  h.fails(function() vec.mat4({ 1, 2, 3 }) end,
          "short table constructor errors")

  h.group("vec: transforms")
  local translated = vec.translate(1, 2, 3)
  near_vec(h, translated:transform_point(vec.v3(0, 0, 0)), 1, 2, 3,
           "translate origin")
  local scaled = vec.scale(2)
  near_vec(h, scaled:transform_point(vec.v3(1, 1, 1)), 2, 2, 2, "uniform scale")
  local nonuniform = vec.scale(2, 3, 4)
  near_vec(h, nonuniform:transform_point(vec.v3(1, 1, 1)), 2, 3, 4,
           "non-uniform scale")
  local chained = vec.translate(1, 2, 3):scale(2)
  near_vec(h, chained:transform_point(vec.v3(1, 1, 1)), 3, 4, 5,
           "translate then scale")
  local reverse = vec.mat4():scale(2):translate(1, 2, 3)
  near_vec(h, reverse:transform_point(vec.v3(1, 1, 1)), 4, 6, 8,
           "scale then translate")
  near_vec(h, vec.transform_vector(vec.translate(1, 2, 3), vec.v3(1, 1, 1)),
           1, 1, 1, "vectors ignore translation")
  near_vec(h, vec.transform_point(vec.translate(1, 2, 3), vec.v3(0, 0, 0)),
           1, 2, 3, "module transform_point")
  near_vec(h, vec.transform_point(vec.v3(1, 2, 3)), 1, 2, 3,
           "transform_point without a matrix")
  local plain_matrix = { 1, 0, 0, 5, 0, 1, 0, 6, 0, 0, 1, 7, 0, 0, 0, 1 }
  near_vec(h, vec.transform_point(plain_matrix, vec.v3(0, 0, 0)), 5, 6, 7,
           "plain matrix table accepted")
  near_vec(h, vec.translate(plain_matrix, 1, 1, 1):transform_point(
             vec.v3(0, 0, 0)), 6, 7, 8, "plain matrix translate")
  h.eq(vec.transpose(identity), identity, "transpose identity")

  h.group("vec: rotations")
  near_vec(h, vec.rotate_z(math.pi / 2):transform_point(x), 0, 1, 0,
           "rotate z")
  near_vec(h, vec.rotate_x(math.pi / 2):transform_point(y), 0, 0, 1,
           "rotate x")
  near_vec(h, vec.rotate_y(math.pi / 2):transform_point(x), 0, 0, -1,
           "rotate y")
  near_vec(h, vec.rotate_z(math.pi):transform_point(vec.v3(1, 2, 3)),
           -1, -2, 3, "rotate z pi")
  local m = vec.mat4():rotate_z(math.pi / 2)
  near_vec(h, m:transform_point(x), 0, 1, 0, "matrix method rotation")

  h.group("vec: camera matrices")
  local view = vec.look_at(vec.v3(0, 0, 5), vec.v3(0, 0, 0), vec.v3(0, 1, 0))
  near_vec(h, view:transform_point(vec.v3(0, 0, 0)), 0, 0, -5,
           "look_at origin")
  near_vec(h, view:transform_point(vec.v3(0, 0, 5)), 0, 0, 0,
           "look_at eye")
  local projection = vec.perspective(math.pi / 2, 1, 1, 100)
  near_vec(h, projection:transform_point(vec.v3(0, 0, -1)), 0, 0, -1,
           "perspective near plane")
  near_vec(h, projection:transform_point(vec.v3(0, 0, -100)), 0, 0, 1,
           "perspective far plane")

  h.group("vec: determinism")
  local first = vec.rotate_z(0.123):translate(4, 5, 6)
      :transform_point(vec.v3(1, 2, 3))
  local second = vec.rotate_z(0.123):translate(4, 5, 6)
      :transform_point(vec.v3(1, 2, 3))
  h.eq(first, second, "repeated transforms match")
  h.contains(tostring(first), "Vec3", "tostring names the type")
end
