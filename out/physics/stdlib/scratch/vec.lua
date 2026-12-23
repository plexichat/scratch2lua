-- scratch.vec -- small, deterministic Vec2 / Vec3 / Mat4 helpers.
--
-- Vectors are plain tables with x, y and (for Vec3) z fields.  Matrices are
-- row-major tables with sixteen numeric slots, m[1] .. m[16]:
--
--   m[1]  m[2]  m[3]  m[4]      row 1
--   m[5]  m[6]  m[7]  m[8]      row 2
--   m[9]  m[10] m[11] m[12]     row 3
--   m[13] m[14] m[15] m[16]     row 4
--
-- Points are column vectors: p' = M * p, so translation lives in m[4], m[8]
-- and m[12].  All helpers are pure: they return a new vector or matrix and
-- never mutate their arguments.  Angles are radians.  No bitwise operators,
-- string.pack, utf8 or goto are used.

local vec = {}

local Vec2 = {}
local Vec3 = {}
local Mat4 = {}

Vec2.__index = Vec2
Vec3.__index = Vec3
Mat4.__index = Mat4

local function is_vec2(v)
  return type(v) == "table" and getmetatable(v) == Vec2
end

local function is_vec3(v)
  return type(v) == "table" and getmetatable(v) == Vec3
end

local function is_mat4(m)
  return type(m) == "table" and getmetatable(m) == Mat4
end

local function number(value, default)
  value = tonumber(value)
  if value == nil then
    return default or 0
  end
  return value
end

-- Vec2 -----------------------------------------------------------------------

function vec.v2(x, y)
  return setmetatable({ x = number(x), y = number(y) }, Vec2)
end

vec.vec2 = vec.v2

function Vec2:clone()
  return vec.v2(self.x, self.y)
end

function Vec2:add(other)
  return vec.v2(self.x + other.x, self.y + other.y)
end

function Vec2:sub(other)
  return vec.v2(self.x - other.x, self.y - other.y)
end

function Vec2:mul(other)
  if type(other) == "number" then
    return vec.v2(self.x * other, self.y * other)
  end
  return vec.v2(self.x * other.x, self.y * other.y)
end

function Vec2:div(other)
  if type(other) == "number" then
    return vec.v2(self.x / other, self.y / other)
  end
  return vec.v2(self.x / other.x, self.y / other.y)
end

function Vec2:dot(other)
  return self.x * other.x + self.y * other.y
end

function Vec2:length()
  return math.sqrt(self.x * self.x + self.y * self.y)
end

function Vec2:normalize()
  local len = self:length()
  if len == 0 then
    return vec.v2(0, 0)
  end
  return vec.v2(self.x / len, self.y / len)
end

function Vec2:lerp(other, t)
  t = number(t)
  return vec.v2(self.x + (other.x - self.x) * t,
                self.y + (other.y - self.y) * t)
end

function Vec2:unpack()
  return self.x, self.y
end

function Vec2.__add(a, b) return a:add(b) end
function Vec2.__sub(a, b) return a:sub(b) end
function Vec2.__mul(a, b) return a:mul(b) end
function Vec2.__div(a, b) return a:div(b) end
function Vec2.__unm(a) return vec.v2(-a.x, -a.y) end

function Vec2.__eq(a, b)
  return a.x == b.x and a.y == b.y
end

function Vec2.__tostring(v)
  return "Vec2(" .. tostring(v.x) .. ", " .. tostring(v.y) .. ")"
end

-- Vec3 -----------------------------------------------------------------------

function vec.v3(x, y, z)
  return setmetatable({ x = number(x), y = number(y), z = number(z) }, Vec3)
end

vec.vec3 = vec.v3

function Vec3:clone()
  return vec.v3(self.x, self.y, self.z)
end

function Vec3:add(other)
  return vec.v3(self.x + other.x, self.y + other.y, self.z + other.z)
end

function Vec3:sub(other)
  return vec.v3(self.x - other.x, self.y - other.y, self.z - other.z)
end

function Vec3:mul(other)
  if type(other) == "number" then
    return vec.v3(self.x * other, self.y * other, self.z * other)
  end
  return vec.v3(self.x * other.x, self.y * other.y, self.z * other.z)
end

function Vec3:div(other)
  if type(other) == "number" then
    return vec.v3(self.x / other, self.y / other, self.z / other)
  end
  return vec.v3(self.x / other.x, self.y / other.y, self.z / other.z)
end

function Vec3:dot(other)
  return self.x * other.x + self.y * other.y + self.z * other.z
end

function Vec3:cross(other)
  return vec.v3(self.y * other.z - self.z * other.y,
                self.z * other.x - self.x * other.z,
                self.x * other.y - self.y * other.x)
end

function Vec3:length()
  return math.sqrt(self.x * self.x + self.y * self.y + self.z * self.z)
end

function Vec3:normalize()
  local len = self:length()
  if len == 0 then
    return vec.v3(0, 0, 0)
  end
  return vec.v3(self.x / len, self.y / len, self.z / len)
end

function Vec3:lerp(other, t)
  t = number(t)
  return vec.v3(self.x + (other.x - self.x) * t,
                self.y + (other.y - self.y) * t,
                self.z + (other.z - self.z) * t)
end

function Vec3:unpack()
  return self.x, self.y, self.z
end

function Vec3.__add(a, b) return a:add(b) end
function Vec3.__sub(a, b) return a:sub(b) end
function Vec3.__mul(a, b) return a:mul(b) end
function Vec3.__div(a, b) return a:div(b) end
function Vec3.__unm(a) return vec.v3(-a.x, -a.y, -a.z) end

function Vec3.__eq(a, b)
  return a.x == b.x and a.y == b.y and a.z == b.z
end

function Vec3.__tostring(v)
  return "Vec3(" .. tostring(v.x) .. ", " .. tostring(v.y) .. ", "
      .. tostring(v.z) .. ")"
end

-- Module-level vector helpers -------------------------------------------------

-- Accept constructor results and plain {x, y[, z]} tables.
local function as_vector(value)
  if is_vec2(value) or is_vec3(value) then
    return value
  end
  if type(value) == "table" and tonumber(value.x) ~= nil
      and tonumber(value.y) ~= nil then
    if value.z ~= nil then
      return vec.v3(value.x, value.y, value.z)
    end
    return vec.v2(value.x, value.y)
  end
  error("scratch.vec: expected a vector", 3)
end

function vec.add(a, b)
  return as_vector(a):add(as_vector(b))
end

function vec.sub(a, b)
  return as_vector(a):sub(as_vector(b))
end

function vec.mul(a, b)
  local value = as_vector(a)
  if type(b) == "number" then
    return value:mul(b)
  end
  return value:mul(as_vector(b))
end

function vec.div(a, b)
  local value = as_vector(a)
  if type(b) == "number" then
    return value:div(b)
  end
  return value:div(as_vector(b))
end

function vec.dot(a, b)
  a, b = as_vector(a), as_vector(b)
  if is_vec3(a) or is_vec3(b) then
    return a.x * b.x + a.y * b.y + (a.z or 0) * (b.z or 0)
  end
  return a.x * b.x + a.y * b.y
end

function vec.cross(a, b)
  a, b = as_vector(a), as_vector(b)
  if is_vec3(a) or is_vec3(b) then
    return vec.v3(a.y * (b.z or 0) - (a.z or 0) * b.y,
                  (a.z or 0) * b.x - a.x * (b.z or 0),
                  a.x * b.y - a.y * b.x)
  end
  return a.x * b.y - a.y * b.x
end

function vec.length(a)
  return as_vector(a):length()
end

function vec.normalize(a)
  return as_vector(a):normalize()
end

function vec.lerp(a, b, t)
  t = number(t)
  if type(a) == "number" then
    return a + (b - a) * t
  end
  return as_vector(a):lerp(as_vector(b), t)
end

-- Clamp a number, or every component of a vector, into [lo, hi].  lo/hi may be
-- numbers or vectors; missing bounds are left unbounded.
function vec.clamp(value, lo, hi)
  local function one(v, l, h)
    if l ~= nil and v < l then v = l end
    if h ~= nil and v > h then v = h end
    return v
  end
  if type(value) == "number" then
    return one(value, tonumber(lo), tonumber(hi))
  end
  local lx = type(lo) == "table" and lo.x or lo
  local ly = type(lo) == "table" and lo.y or lo
  local hx = type(hi) == "table" and hi.x or hi
  local hy = type(hi) == "table" and hi.y or hi
  if value.z ~= nil then
    local lz = type(lo) == "table" and lo.z or lo
    local hz = type(hi) == "table" and hi.z or hi
    return vec.v3(one(value.x, lx, hx), one(value.y, ly, hy),
                  one(value.z, lz, hz))
  end
  return vec.v2(one(value.x, lx, hx), one(value.y, ly, hy))
end

-- Mat4 -----------------------------------------------------------------------

local function mat_from(values)
  local m = {}
  for i = 1, 16 do
    m[i] = number(values[i])
  end
  return setmetatable(m, Mat4)
end

-- Accept Mat4 values and plain 16-element row-major tables.
local function matrix_value(value)
  if is_mat4(value) then
    return value
  end
  if type(value) == "table" and #value == 16 then
    return mat_from(value)
  end
  return nil
end

-- mat4() -> identity; mat4(a1..a16) -> row-major matrix; mat4(m) -> copy.
function vec.mat4(...)
  local n = select("#", ...)
  if n == 0 then
    return mat_from({ 1, 0, 0, 0,
                      0, 1, 0, 0,
                      0, 0, 1, 0,
                      0, 0, 0, 1 })
  end
  if n == 1 then
    local source = ...
    if is_mat4(source) then
      return mat_from(source)
    end
    if type(source) == "table" then
      if #source ~= 16 then
        error("scratch.vec.mat4 expects a 16-element table", 2)
      end
      return mat_from(source)
    end
  end
  local values = { ... }
  if #values ~= 16 then
    error("scratch.vec.mat4 expects 0, 16 or a 16-element table", 2)
  end
  return mat_from(values)
end

function vec.mat4_identity()
  return vec.mat4()
end

vec.identity = vec.mat4_identity

function vec.mat4_get(m, row, col)
  return m[(row - 1) * 4 + col]
end

-- Row-major matrix product a * b.
function vec.mat4_multiply(a, b)
  local out = {}
  for row = 1, 4 do
    local r = (row - 1) * 4
    local a1 = a[r + 1]
    local a2 = a[r + 2]
    local a3 = a[r + 3]
    local a4 = a[r + 4]
    for col = 1, 4 do
      out[r + col] = a1 * b[col] + a2 * b[4 + col] + a3 * b[8 + col]
          + a4 * b[12 + col]
    end
  end
  return mat_from(out)
end

vec.multiply = vec.mat4_multiply

-- Normalise (matrix, x, y, z) or (x, y, z) argument lists.  The matrix form
-- post-multiplies onto m; the short form builds from identity.
local function matrix_and_args(m, x, y, z)
  local matrix = matrix_value(m)
  if matrix then
    return matrix, number(x), number(y), number(z)
  end
  return vec.mat4(), number(m), number(x, 0), number(y, 0)
end

function vec.mat4_translate(m, x, y, z)
  m, x, y, z = matrix_and_args(m, x, y, z)
  local t = mat_from({ 1, 0, 0, x,
                       0, 1, 0, y,
                       0, 0, 1, z,
                       0, 0, 0, 1 })
  return vec.mat4_multiply(m, t)
end

vec.translate = vec.mat4_translate

function vec.mat4_scale(m, x, y, z)
  local matrix = matrix_value(m)
  if matrix then
    m = matrix
    x = number(x, 1)
    y = number(y, x)
    z = number(z, x)
  else
    z = y
    y = x
    x = number(m, 1)
    y = number(y, x)
    z = number(z, x)
    m = vec.mat4()
  end
  local s = mat_from({ x, 0, 0, 0,
                       0, y, 0, 0,
                       0, 0, z, 0,
                       0, 0, 0, 1 })
  return vec.mat4_multiply(m, s)
end

vec.scale = vec.mat4_scale

local function rotation(m, angle, kind)
  angle = number(angle)
  local c = math.cos(angle)
  local s = math.sin(angle)
  local r
  if kind == "x" then
    r = mat_from({ 1, 0, 0, 0,
                   0, c, -s, 0,
                   0, s, c, 0,
                   0, 0, 0, 1 })
  elseif kind == "y" then
    r = mat_from({ c, 0, s, 0,
                   0, 1, 0, 0,
                  -s, 0, c, 0,
                   0, 0, 0, 1 })
  else
    r = mat_from({ c, -s, 0, 0,
                   s, c, 0, 0,
                   0, 0, 1, 0,
                   0, 0, 0, 1 })
  end
  return vec.mat4_multiply(m, r)
end

local function rotation_args(m, angle)
  local matrix = matrix_value(m)
  if matrix then
    return matrix, angle
  end
  return vec.mat4(), m
end

function vec.mat4_rotate_x(m, angle)
  m, angle = rotation_args(m, angle)
  return rotation(m, angle, "x")
end

vec.rotate_x = vec.mat4_rotate_x

function vec.mat4_rotate_y(m, angle)
  m, angle = rotation_args(m, angle)
  return rotation(m, angle, "y")
end

vec.rotate_y = vec.mat4_rotate_y

function vec.mat4_rotate_z(m, angle)
  m, angle = rotation_args(m, angle)
  return rotation(m, angle, "z")
end

vec.rotate_z = vec.mat4_rotate_z

-- Right-handed perspective projection, camera looking down -Z, clip space
-- z in [-1, 1] (the OpenGL convention).
function vec.mat4_perspective(fovy, aspect, near, far)
  fovy = number(fovy, math.pi / 3)
  aspect = number(aspect, 1)
  near = number(near, 0.1)
  far = number(far, 1000)
  local f = 1 / math.tan(fovy / 2)
  return mat_from({
    f / aspect, 0, 0, 0,
    0, f, 0, 0,
    0, 0, (far + near) / (near - far), (2 * far * near) / (near - far),
    0, 0, -1, 0,
  })
end

vec.perspective = vec.mat4_perspective

-- Right-handed look-at view matrix.
function vec.mat4_look_at(eye, target, up)
  local f = vec.v3(target.x - eye.x, target.y - eye.y, target.z - eye.z):normalize()
  up = up or vec.v3(0, 1, 0)
  local s = f:cross(up):normalize()
  local u = s:cross(f)
  return mat_from({
    s.x, s.y, s.z, -(s.x * eye.x + s.y * eye.y + s.z * eye.z),
    u.x, u.y, u.z, -(u.x * eye.x + u.y * eye.y + u.z * eye.z),
    -f.x, -f.y, -f.z, f.x * eye.x + f.y * eye.y + f.z * eye.z,
    0, 0, 0, 1,
  })
end

vec.look_at = vec.mat4_look_at

-- Transform a point (w = 1) and divide by the resulting w when it is neither
-- 0 nor 1.  Points may be Vec3/Vec2 tables or {x,y,z,w} tables.
function vec.mat4_transform_point(m, p)
  local matrix = matrix_value(m)
  if matrix then
    m = matrix
  else
    p = m
    m = vec.mat4()
  end
  if type(p) ~= "table" then
    error("scratch.vec.transform_point expects a point", 2)
  end
  local x = number(p.x)
  local y = number(p.y)
  local z = number(p.z)
  local w = p.w
  if w == nil then
    w = 1
  else
    w = number(w, 1)
  end
  local nx = m[1] * x + m[2] * y + m[3] * z + m[4] * w
  local ny = m[5] * x + m[6] * y + m[7] * z + m[8] * w
  local nz = m[9] * x + m[10] * y + m[11] * z + m[12] * w
  local nw = m[13] * x + m[14] * y + m[15] * z + m[16] * w
  if nw ~= 0 and nw ~= 1 then
    nx = nx / nw
    ny = ny / nw
    nz = nz / nw
  end
  return vec.v3(nx, ny, nz)
end

vec.transform_point = vec.mat4_transform_point

-- Transform a direction (w = 0); the translation column is ignored.
function vec.mat4_transform_vector(m, p)
  local x = number(p.x)
  local y = number(p.y)
  local z = number(p.z)
  return vec.v3(m[1] * x + m[2] * y + m[3] * z,
                m[5] * x + m[6] * y + m[7] * z,
                m[9] * x + m[10] * y + m[11] * z)
end

vec.transform_vector = vec.mat4_transform_vector

function vec.mat4_transpose(m)
  return mat_from({
    m[1], m[5], m[9], m[13],
    m[2], m[6], m[10], m[14],
    m[3], m[7], m[11], m[15],
    m[4], m[8], m[12], m[16],
  })
end

vec.transpose = vec.mat4_transpose

-- Mat4 methods ---------------------------------------------------------------

function Mat4:clone()
  return vec.mat4(self)
end

function Mat4:get(row, col)
  return self[(row - 1) * 4 + col]
end

function Mat4:multiply(other)
  return vec.mat4_multiply(self, other)
end

function Mat4:translate(x, y, z)
  return vec.mat4_translate(self, x, y, z)
end

function Mat4:scale(x, y, z)
  return vec.mat4_scale(self, x, y, z)
end

function Mat4:rotate_x(angle)
  return vec.mat4_rotate_x(self, angle)
end

function Mat4:rotate_y(angle)
  return vec.mat4_rotate_y(self, angle)
end

function Mat4:rotate_z(angle)
  return vec.mat4_rotate_z(self, angle)
end

function Mat4:transform_point(p)
  return vec.mat4_transform_point(self, p)
end

function Mat4:transform_vector(p)
  return vec.mat4_transform_vector(self, p)
end

function Mat4:transpose()
  return vec.mat4_transpose(self)
end

function Mat4.__mul(a, b)
  if is_mat4(b) then
    return vec.mat4_multiply(a, b)
  end
  return vec.mat4_transform_point(a, b)
end

function Mat4.__eq(a, b)
  for i = 1, 16 do
    if a[i] ~= b[i] then
      return false
    end
  end
  return true
end

function Mat4.__tostring(m)
  local rows = {}
  for row = 1, 4 do
    local cols = {}
    for col = 1, 4 do
      cols[#cols + 1] = tostring(m[(row - 1) * 4 + col])
    end
    rows[#rows + 1] = table.concat(cols, ", ")
  end
  return "Mat4[" .. table.concat(rows, "; ") .. "]"
end

-- Expose the metatables so callers can type-check with getmetatable.
vec.Vec2 = Vec2
vec.Vec3 = Vec3
vec.Mat4 = Mat4
vec.is_vec2 = is_vec2
vec.is_vec3 = is_vec3
vec.is_mat4 = is_mat4

return vec
