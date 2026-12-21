-- Method dispatch through metatables: `obj:method()` resolved via a shared
-- __index table, plus a __index function variant.
local N = tonumber(arg and arg[1]) or 1200000

local Vec = {}
Vec.__index = Vec

function Vec.new(x, y)
  return setmetatable({ x = x, y = y }, Vec)
end

function Vec:dot(o)
  return self.x * o.x + self.y * o.y
end

function Vec:norm2()
  return self.x * self.x + self.y * self.y
end

function Vec:scaled(k)
  return setmetatable({ x = self.x * k, y = self.y * k }, Vec)
end

local t0 = os.clock()

local objs = {}
for i = 1, 64 do objs[i] = Vec.new(i, i + 1) end

-- __index table lookup on every call.
local acc = 0
for i = 1, N do
  local o = objs[(i % 64) + 1]
  acc = acc + o:dot(o) + o:norm2()
end

-- A method that allocates a new instance, so dispatch is mixed with
-- table construction and setmetatable.
for i = 1, N // 8 do
  local o = objs[(i % 64) + 1]
  local s = o:scaled(2)
  acc = acc + s.x + s.y
end

-- __index as a function: every miss runs a Lua function.
local Fn = {}
Fn.__index = function(t, k) return Fn[k] end
function Fn:step(v)
  self.v = self.v + v
  return self.v
end

local f = setmetatable({ v = 0 }, Fn)
for i = 1, N // 2 do
  f:step(1)
end
acc = acc + f.v

local dt = os.clock() - t0

print(string.format("TIME %.6f", dt))
print("RESULT " .. acc)
