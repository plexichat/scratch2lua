-- Coroutine switching: producer/consumer, nested ping-pong, generators.
local N = tonumber(arg and arg[1]) or 150000

local t0 = os.clock()

-- 1. Producer/consumer: one yield per item.
local function producer(n)
  return coroutine.wrap(function()
    for i = 1, n do
      coroutine.yield(i)
    end
  end)
end

local sum = 0
local gen = producer(N)
for i = 1, N do
  sum = sum + gen()
end

-- 2. Ping-pong between two coroutines.
local function pingpong(n)
  local a, b
  a = coroutine.wrap(function()
    for i = 1, n do
      coroutine.yield(i)
    end
  end)
  b = coroutine.wrap(function()
    for i = 1, n do
      coroutine.yield(i * 2)
    end
  end)
  local acc = 0
  for i = 1, n do
    acc = acc + a() + b()
  end
  return acc
end
local pp = pingpong(N // 4)

-- 3. Deep-ish nesting: a generator that yields from a loop of generators.
local function counter(n)
  return coroutine.wrap(function()
    for i = 1, n do coroutine.yield(i) end
  end)
end
local nested = 0
for round = 1, 20 do
  local c = counter(1000)
  for i = 1, 1000 do nested = nested + c() end
end

local dt = os.clock() - t0

print(string.format("TIME %.6f", dt))
print("RESULT " .. (sum + pp + nested))
