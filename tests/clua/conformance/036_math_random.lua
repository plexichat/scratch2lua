math.randomseed(12345)
print(math.random(), math.random(), math.random())
math.randomseed(7, 11)
print(math.random(10), math.random(5, 10), math.random(0))
math.randomseed(12345)
local n = 0
for i = 1, 20 do n = n + math.random(1, 6) end
print(n)
local lo, hi = 100, 99
print((pcall(math.random, lo, hi)))
