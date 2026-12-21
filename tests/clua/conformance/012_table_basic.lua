local t = {10, 20, 30}
print(#t, t[1], t[3], t[4])
t[4] = 40
print(#t, t[4])
t.x = 5
t["y z"] = 6
print(t.x, t["y z"])
local u = {a = 1, [2] = "two", [true] = "yes", [1.5] = "half"}
print(u.a, u[2], u[true], u[1.5])
print(#u, #t)
local mt = {__len = function() return 99 end}
print(#setmetatable({1, 2}, mt))
