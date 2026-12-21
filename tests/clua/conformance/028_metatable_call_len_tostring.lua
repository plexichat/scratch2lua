local mt = {
  __call = function(self, a, b) return self.base + a + b end,
  __len = function(self) return self.n end,
  __tostring = function(self) return "OBJ(" .. self.base .. ")" end,
}
local o = setmetatable({base = 10, n = 7}, mt)
print(o(1, 2))
print(#o)
print(tostring(o))
print(("%s"):format(o))
local t = setmetatable({}, {__call = function(self, ...) return select("#", ...) end})
print(t(1, nil, 3))
