local t = {}
print(#t)
t[1] = "a"; print(#t)
t[2] = "b"; print(#t)
t[4] = "d"; print(#t)
t[3] = "c"; print(#t)
t[4] = nil; print(#t)
t = {1, 2, nil, 4}
print(#t == 2 or #t == 4)
t = {[1] = 1, [2] = 2, [3] = 3}
print(#t)
local u = {10, 20, 30}
table.remove(u)
print(#u, u[3])
u[5] = 50
print(#u)
