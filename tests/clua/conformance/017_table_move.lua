local a = {1, 2, 3, 4, 5}
local b = table.move(a, 2, 4, 1)
print(table.concat(a, ","), table.concat(b, ","), rawequal(a, b))
table.move(a, 1, 3, 3)
print(table.concat(a, ","))
local c = {}
table.move({7, 8, 9}, 1, 3, 2, c)
print(table.concat(c, ","))
