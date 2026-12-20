function add(a, b) return a + b end
print(add(2, 3))
local function fact(n) if n <= 1 then return 1 end return n * fact(n - 1) end
print(fact(6))
local t = {}
function t.f(x) return x * 2 end
function t:g(x) return self.f(x) + 1 end
print(t.f(3), t:g(3))
local mt = {__index = t}
local u = setmetatable({}, mt)
print(u:g(4))
local function vararg(a, ...) return a, select("#", ...) end
print(vararg(1, 2, 3))
local obj = {n = 4}
function obj:m(x, ...) return self.n + x, ... end
print(obj:m(1, 2, 3))
