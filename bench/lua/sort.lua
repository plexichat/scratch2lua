-- table.sort: default numeric order, a Lua comparator, string keys, and
-- the already-sorted / reverse-sorted shapes.
local N = tonumber(arg and arg[1]) or 150000

local t0 = os.clock()

local arr = {}
for i = 1, N do arr[i] = (i * 7919) % N end

table.sort(arr)
local ok1 = arr[1] == 0 and arr[N] == N - 1

table.sort(arr, function(a, b) return a > b end)
local ok2 = arr[1] == N - 1 and arr[N] == 0

-- Already sorted: the cheap path for a good implementation.
table.sort(arr)
table.sort(arr)

-- Strings, so comparisons go through string ordering.
local words = {}
for i = 1, N // 4 do
  words[i] = string.format("w%06d", (i * 104729) % (N // 4))
end
table.sort(words)
local ok3 = words[1] <= words[#words]

local checksum = 0
for i = 1, N, N // 64 do
  checksum = checksum + arr[i]
end
checksum = checksum + #words + (ok1 and 1 or 0) + (ok2 and 1 or 0) + (ok3 and 1 or 0)

local dt = os.clock() - t0

print(string.format("TIME %.6f", dt))
print("RESULT " .. checksum)
