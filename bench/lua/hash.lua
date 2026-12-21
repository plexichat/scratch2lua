-- String-keyed hash table churn: hashing, probing, rehash, delete.
-- Keys are built before the timer so the case measures table work, not
-- string concatenation.
local N = tonumber(arg and arg[1]) or 400000

local keys = {}
local absent = {}
for i = 1, N do
  keys[i] = "key:" .. i
  absent[i] = "absent:" .. i
end

local t0 = os.clock()

-- Insert: grows the table through several rehashes.
local t = {}
for i = 1, N do t[keys[i]] = i end

-- Lookup every key.
local sum = 0
for i = 1, N do sum = sum + t[keys[i]] end

-- Delete half: leaves tombstones / dead slots behind.
for i = 1, N, 2 do t[keys[i]] = nil end

-- Iterate the survivors.
local count = 0
for k, v in pairs(t) do count = count + 1 end

-- Reinsert the deleted half: reuses the freed slots.
for i = 1, N, 2 do t[keys[i]] = i * 2 end

-- Misses: probe chains that end in an empty slot.
local miss = 0
for i = 1, N do
  if t[absent[i]] then miss = miss + 1 end
end

local dt = os.clock() - t0

print(string.format("TIME %.6f", dt))
print("RESULT " .. (sum + count + miss + #t))
