local base = {a = 1}
local t = setmetatable({b = 2}, {__index = base})
print(t.a, t.b, t.c)
local mt = {__index = function(self, k) if k == "dyn" then return 42 end end}
local u = setmetatable({}, mt)
print(u.dyn, u.nope)
local chain = setmetatable({}, {__index = setmetatable({x = "deep"}, {__index = base})})
print(chain.x, chain.a)
print(getmetatable(t).__index == base)
