local mt = {}
local function obj(n) return setmetatable({n = n}, mt) end
mt.__add = function(a, b) return obj(a.n + b.n) end
mt.__sub = function(a, b) return obj(a.n - b.n) end
mt.__mul = function(a, b) return obj(a.n * b.n) end
mt.__div = function(a, b) return obj(a.n / b.n) end
mt.__idiv = function(a, b) return obj(a.n // b.n) end
mt.__mod = function(a, b) return obj(a.n % b.n) end
mt.__pow = function(a, b) return obj(a.n ^ b.n) end
mt.__unm = function(a) return obj(-a.n) end
mt.__band = function(a, b) return obj(a.n & b.n) end
mt.__bor = function(a, b) return obj(a.n | b.n) end
mt.__bxor = function(a, b) return obj(a.n ~ b.n) end
mt.__shl = function(a, b) return obj(a.n << b.n) end
mt.__shr = function(a, b) return obj(a.n >> b.n) end
mt.__bnot = function(a) return obj(~a.n) end
mt.__concat = function(a, b) return "cat" end
local a, b = obj(10), obj(3)
print((a+b).n, (a-b).n, (a*b).n, (a/b).n)
print((a//b).n, (a%b).n, (a^b).n, (-a).n)
print((a&b).n, (a|b).n, (a~b).n, (a<<b).n, (a>>b).n, (~a).n)
print(a .. b)
print((pcall(function() return a + 1 end)))
