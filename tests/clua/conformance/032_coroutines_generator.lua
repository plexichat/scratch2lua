local function range(n)
  return coroutine.wrap(function()
    for i = 1, n do coroutine.yield(i) end
  end)
end
for v in range(4) do io.write(v, " ") end
print()
local gen = coroutine.wrap(function()
  local a, b = 0, 1
  while true do
    coroutine.yield(a)
    a, b = b, a + b
  end
end)
for i = 1, 10 do io.write(gen(), " ") end
print()
local co = coroutine.create(function() coroutine.yield("a"); coroutine.yield("b") end)
while true do
  local ok, v = coroutine.resume(co)
  if not ok or v == nil then break end
  print(v)
end
