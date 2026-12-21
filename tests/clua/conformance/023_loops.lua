local i = 0
while i < 3 do i = i + 1; io.write(i, " ") end
print()
local j = 0
repeat j = j + 1 until j >= 3
print(j)
local k = 0
while true do
  k = k + 1
  if k == 5 then break end
end
print(k)
local m = 0
repeat
  m = m + 1
  if m == 2 then break end
until false
print(m)
