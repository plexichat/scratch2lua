local function sum(n)
  if n == 0 then return 0 end
  return n + sum(n - 1)
end
print(sum(2000))
local function fib(n)
  if n < 2 then return n end
  return fib(n - 1) + fib(n - 2)
end
print(fib(15))
local function even(n) if n == 0 then return true end return odd(n - 1) end
function odd(n) if n == 0 then return false end return even(n - 1) end
print(even(100), even(101))
