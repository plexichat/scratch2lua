-- String building and manipulation: concat, format, gsub, find/sub, table.concat.
local N = tonumber(arg and arg[1]) or 60000

local t0 = os.clock()

-- 1. Incremental concatenation (short strings, interning pressure).
local s = ""
for i = 1, N do
  s = s .. "x"
end
local len1 = #s

-- 2. string.format in a loop.
local parts = {}
for i = 1, N do
  parts[i] = string.format("%d:%s:%.3f", i, "k", i * 0.5)
end
local len2 = 0
for i = 1, N do len2 = len2 + #parts[i] end

-- 3. table.concat of many pieces.
local joined = table.concat(parts, ",")
local len3 = #joined

-- 4. gsub over a long string.
local text = string.rep("alpha beta gamma delta ", 2000)
local replaced, count = text:gsub("a", "A")

-- 5. find / sub / byte / char scanning.
local hits = 0
local pos = 1
while true do
  local a, b = text:find("gamma", pos, true)
  if not a then break end
  hits = hits + 1
  pos = b + 1
end
local codes = 0
for i = 1, 2000 do
  codes = codes + text:byte(i)
end
local built = {}
for i = 1, 1000 do
  built[i] = string.char(65 + (i % 26))
end
local len4 = #table.concat(built)

-- 6. upper/lower/rep/sub chains.
local acc = 0
for i = 1, 2000 do
  local piece = ("Hello World"):lower():upper():sub(1, 5):rep(2)
  acc = acc + #piece
end

local dt = os.clock() - t0

print(string.format("TIME %.6f", dt))
print("RESULT " .. (len1 + len2 + len3 + count + hits + codes + len4 + acc))
