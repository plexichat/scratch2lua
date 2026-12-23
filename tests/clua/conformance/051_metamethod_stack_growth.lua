-- A metamethod call can grow the register stack while the caller still holds
-- destination registers for GETFIELD/SELF/comparisons/arithmetic. The result
-- must land in the frame's new register slots, not the old allocation.
local function descend(n)
  if n <= 0 then return "!" end
  return descend(n - 1)
end

local t = setmetatable({}, {
  __index = function(_, key)
    local value = key .. descend(160)
    if key == "method" then
      return function(_, x) return x * 2 end
    end
    return value
  end,
  __len = function() return #descend(120) end,
  __add = function(a, b) return descend(140) end,
  __lt = function() return true end,
})

print(t.alpha)
print(t.beta)
print(t:method(21))
print(#t)
print(t + 1)
print(t < t)
