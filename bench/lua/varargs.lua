-- Vararg calls: pass-through, select('#'), table packing, and the
-- select(i, ...) loop that walks the arguments.
local N = tonumber(arg and arg[1]) or 600000

local function sum3(a, b, c)
  return a + b + c
end

local function pass(...)
  return sum3(...)
end

local function count(...)
  return select('#', ...)
end

local function pack(...)
  local t = {...}
  return #t
end

local function sumall(...)
  local s = 0
  for i = 1, select('#', ...) do
    s = s + (select(i, ...))
  end
  return s
end

local t0 = os.clock()

local acc = 0
for i = 1, N do
  acc = acc + pass(i, i + 1, i + 2)
  acc = acc + count(i, i + 1, i + 2, i + 3)
  acc = acc + pack(i, i + 1, i + 2)
  acc = acc + sumall(i, i + 1, i + 2, i + 3)
end

local dt = os.clock() - t0

print(string.format("TIME %.6f", dt))
print("RESULT " .. acc)
