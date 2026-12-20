local store = {}
local t = setmetatable({}, {
  __index = store,
  __newindex = function(self, k, v) store[k] = v * 2 end,
})
t.x = 5
print(t.x, rawget(t, "x"), store.x)
local target = {}
local u = setmetatable({}, {__newindex = target})
u.a = 1
print(u.a, target.a)
u.a = 2
print(u.a, target.a)
local v = setmetatable({}, {__newindex = {}})
v.q = 7
print(rawget(v, "q"))
