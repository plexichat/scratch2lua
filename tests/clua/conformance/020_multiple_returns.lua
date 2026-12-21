local function f() return 1, 2, 3 end
local function g() return f() end
print(f())
print((f()))
print(f(), 10)
print(10, f())
print(g())
local a, b, c, d = f()
print(a, b, c, d)
local t = {f()}
print(#t, t[1], t[3])
local t2 = {f(), 9}
print(#t2, t2[1], t2[2])
print(select("#", f()))
return "ignored"
