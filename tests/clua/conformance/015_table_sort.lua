local t = {5, 1, 4, 2, 3}
table.sort(t)
print(table.concat(t, ","))
table.sort(t, function(a, b) return a > b end)
print(table.concat(t, ","))
local s = {"pear", "apple", "fig"}
table.sort(s)
print(table.concat(s, ","))
table.sort(s, function(a, b) return #a < #b end)
print(table.concat(s, ","))
table.sort(t)
print(t[1], #t)
