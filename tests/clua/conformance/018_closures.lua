local function make(n)
  local x = n
  return function(d) x = x + d; return x end,
         function() return x end
end
local inc, get = make(10)
print(inc(1), inc(2), get())
local fs = {}
for i = 1, 3 do fs[i] = function() return i end end
print(fs[1](), fs[2](), fs[3]())
local x = 1
local f = function() return x end
x = 2
print(f())
do
  local x = 3
  local g = function() return x end
  print(g())
end
print(f())
