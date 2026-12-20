local t = {10, 20, 30}
print(table.unpack(t))
print(select("#", table.unpack(t)))
print(table.unpack(t, 2))
print(table.unpack(t, 2, 3))
print(table.unpack(t, 4))
local p = table.pack(1, nil, 3)
print(p.n, p[1], p[2], p[3], #p)
print(select("#", table.unpack(t, 1, 0)))
