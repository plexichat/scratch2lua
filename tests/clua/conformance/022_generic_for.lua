local t = {10, 20, 30}
for i, v in ipairs(t) do print(i, v) end
for i, v in ipairs({}) do print("never") end
local mt = {__index = function(_, k) return k * 100 end}
for i, v in ipairs(setmetatable({1, 2}, mt)) do
  if i > 4 then break end
  print(i, v)
end
local function iter(state, control)
  control = control + 1
  if control > state.max then return nil end
  return control, control * control
end
for k, v in iter, {max = 3}, 0 do print(k, v) end
local s = 0
for _, v in pairs({a = 1, b = 2, c = 3}) do s = s + v end
print(s)
