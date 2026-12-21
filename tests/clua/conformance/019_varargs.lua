local function count(...) return select("#", ...) end
local function first(...) return ... end
local function tail(a, ...) return a, select("#", ...), ... end
print(count(), count(nil), count(1, nil, 3))
print(first(1, 2, 3))
print(tail(0, 1, 2, 3))
print(select(2, "a", "b", "c"))
print(select(-1, "a", "b", "c"))
print(select("#"))
local function pack(...) return table.pack(...) end
local p = pack(1, nil, 3)
print(p.n, p[1], p[2], p[3])
