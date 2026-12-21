local t = {1, 2, 3}
print(table.concat(t))
print(table.concat(t, "-"))
print(table.concat(t, ",", 2))
print(table.concat(t, ",", 2, 3))
print(table.concat({}, ","))
print((pcall(table.concat, {"a", true}, ",")))
