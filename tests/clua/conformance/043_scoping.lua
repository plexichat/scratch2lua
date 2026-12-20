local x = 1
do
  local x = 2
  print(x)
end
print(x)
local y = 1
do
  local z = y + 1
  print(z)
end
local function f(a)
  local a = a + 1
  do
    local b = a
    a = a + 1
    return a, b
  end
end
print(f(10))
local q = 5
local function g()
  local q = 6
  return q
end
print(g(), q)
