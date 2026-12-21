for w in string.gmatch("one two three", "%a+") do io.write(w, "|") end
print()
for k, v in string.gmatch("a=1,b=2", "(%w+)=(%w+)") do print(k, v) end
local n = 0
for _ in string.gmatch("abc", "") do n = n + 1 end
print(n)
for x in string.gmatch("a1b22c333", "%d+") do print(x) end
for a, b in string.gmatch("abc", "()(.)") do print(a, b) end
