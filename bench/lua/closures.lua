-- Closure creation and upvalue access: OP_CLOSURE, open/closed upvalues,
-- calls through freshly created closures.
local N = tonumber(arg and arg[1]) or 1000000

local t0 = os.clock()

-- A fresh closure per iteration, each with its own upvalue.
local function make_counter(start)
  local n = start
  return function()
    n = n + 1
    return n
  end
end

local acc = 0
local live = {}
for i = 1, N do
  local c = make_counter(i)
  acc = acc + c() + c()
  live[(i % 32) + 1] = c
end

-- Call the closures that survived the loop.
for i = 1, N do
  acc = acc + live[(i % 32) + 1]()
end

-- Two closures sharing one upvalue.
local function make_pair(base)
  local v = base
  return function()
    v = v + 1
    return v
  end, function()
    return v
  end
end

local total = 0
for i = 1, N // 4 do
  local inc, get = make_pair(i)
  inc()
  inc()
  total = total + get()
end

-- A closure that captures a loop variable and is called after the loop.
local fns = {}
for i = 1, 64 do
  fns[i] = function() return i end
end
for i = 1, 64 do
  total = total + fns[i]()
end

local dt = os.clock() - t0

print(string.format("TIME %.6f", dt))
print("RESULT " .. (acc + total))
