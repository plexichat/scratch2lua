local acc = 0
for i = 1, 20000 do
  local t = {i, tostring(i), {i * 2}}
  acc = acc + t[1] + #t[2] + t[3][1]
end
print(acc)
collectgarbage()
local s = 0
for i = 1, 1000 do
  local co = coroutine.wrap(function() coroutine.yield(i); return i * 2 end)
  s = s + co()
end
print(s)
print(type(collectgarbage("count")))
print(collectgarbage("collect") == 0)
