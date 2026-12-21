for i = 1, 5 do io.write(i, " ") end
print()
for i = 5, 1, -2 do io.write(i, " ") end
print()
for i = 1, 3, 0.5 do io.write(i, " ") end
print()
for i = 1.0, 2 do io.write(i, "|", math.type(i), " ") end
print()
for i = 3, 1 do print("never") end
local sum = 0
for i = 1, 10 do sum = sum + i end
print(sum)
for i = 1, 3 do
  if i == 2 then break end
  print("i", i)
end
local n = 0
for i = 1, 3 do
  for j = 1, 3 do
    if j == 2 then break end
    n = n + 1
  end
end
print(n)
