-- Recursive fibonacci: call overhead, integer arithmetic, comparison.
local n = tonumber(arg and arg[1]) or 32

local function fib(x)
  if x < 2 then return x end
  return fib(x - 1) + fib(x - 2)
end

local t0 = os.clock()
local r = fib(n)
local dt = os.clock() - t0

print(string.format("TIME %.6f", dt))
print("RESULT " .. r)
