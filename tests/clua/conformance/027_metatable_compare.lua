local mt = {}
mt.__eq = function(a, b) return a.id == b.id end
mt.__lt = function(a, b) return a.id < b.id end
mt.__le = function(a, b) return a.id <= b.id end
local function o(id) return setmetatable({id = id}, mt) end
local a, b, c = o(1), o(2), o(1)
print(a == c, a == b, a ~= b)
print(a < b, b < a, a <= c, c <= a)
print(a > b, b > a, a >= c)
local p = setmetatable({}, {__eq = function() return true end})
local q = setmetatable({}, {__eq = function() return false end})
print(p == q)
print((pcall(function() return {} < {} end)))
