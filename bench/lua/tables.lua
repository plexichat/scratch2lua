-- Table churn: array insert/remove, hash insert/lookup/delete, pairs, sort.
local N = tonumber(arg and arg[1]) or 8000

local t0 = os.clock()

-- 1. Array insert/remove at both ends.
local list = {}
for i = 1, N do
  list[#list + 1] = i
end
local removed = 0
for i = 1, N // 2 do
  removed = removed + table.remove(list, 1)
end
for i = 1, N // 2 do
  table.insert(list, 1, i)
end
local len1 = #list

-- 2. Hash table insert, lookup, delete.
local hash = {}
for i = 1, N do
  hash["key" .. i] = i
end
local sum = 0
for i = 1, N do
  sum = sum + hash["key" .. i]
end
for i = 1, N, 2 do
  hash["key" .. i] = nil
end
local count = 0
for k, v in pairs(hash) do
  count = count + 1
end

-- 3. Integer-keyed table with mixed access.
local mixed = {}
for i = 1, N do
  mixed[i] = i * 2
end
for i = 1, N, 3 do
  mixed[i] = nil
end
local sum2 = 0
for i = 1, N do
  local v = mixed[i]
  if v then sum2 = sum2 + v end
end

-- 4. Sort.
local arr = {}
for i = 1, N do
  arr[i] = (i * 7919) % N
end
table.sort(arr)
local sorted = arr[1] == 0 and arr[N] == N - 1

-- 5. Nested tables and field access.
local objs = {}
for i = 1, N // 4 do
  objs[i] = { x = i, y = i * 2, name = "o" .. i }
end
local sum3 = 0
for i = 1, N // 4 do
  local o = objs[i]
  sum3 = sum3 + o.x + o.y + #o.name
end

local dt = os.clock() - t0

print(string.format("TIME %.6f", dt))
print("RESULT " .. (len1 + removed + sum + count + sum2 + sum3 + (sorted and 1 or 0)))
