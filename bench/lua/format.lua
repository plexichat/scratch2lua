-- string.format heavy: integer, float, hex, width/precision and %q
-- conversions, plus the temporary strings they allocate.
local N = tonumber(arg and arg[1]) or 100000

local t0 = os.clock()

local acc = 0
for i = 1, N do
  local s = string.format("%d:%s:%.3f:%x:%5.2f:%08d", i, "tag", i * 0.5, i, i * 0.25, i)
  acc = acc + #s
end

for i = 1, N // 2 do
  local s = string.format("%q|%s|%g|%e", "a\tb", i, i * 1.5, i * 0.001)
  acc = acc + #s
end

for i = 1, N // 4 do
  local s = string.format("%-8s|%+6d|%c", "name", i, 65 + (i % 26))
  acc = acc + #s
end

local dt = os.clock() - t0

print(string.format("TIME %.6f", dt))
print("RESULT " .. acc)
