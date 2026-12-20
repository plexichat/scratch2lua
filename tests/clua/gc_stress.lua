local function sum(n)
  if n == 0 then return 0 end
  return n + sum(n - 1)
end

assert(sum(10000) == 50005000)

local acc = 0
for i = 1, 50000 do
  local t = {i, tostring(i), {i * 2}}
  acc = acc + t[1] + #t[2] + t[3][1]
end
assert(acc == 3750313894)

for i = 1, 1000 do
  local co = coroutine.wrap(function()
    coroutine.yield(i)
    return i * 2
  end)
  assert(co() == i)
end

for i = 1, 500 do
  local co = coroutine.wrap(function() error("wrapped") end)
  local ok, err = pcall(co)
  assert(not ok and tostring(err):match("wrapped"))
end

collectgarbage()
collectgarbage("collect")
print("gc ok")
