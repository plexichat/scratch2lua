-- Binary trees (benchmarks game): allocation rate, GC pressure, table construction.
local maxDepth = tonumber(arg and arg[1]) or 13

local function BottomUpTree(depth)
  if depth > 0 then
    depth = depth - 1
    local left, right = BottomUpTree(depth), BottomUpTree(depth)
    return { left, right }
  else
    return {}
  end
end

local function ItemCheck(tree)
  if tree[1] then
    return 1 + ItemCheck(tree[1]) + ItemCheck(tree[2])
  else
    return 1
  end
end

local t0 = os.clock()
local longLived = BottomUpTree(maxDepth)
local check = ItemCheck(longLived)
local iterations = 2 ^ (maxDepth - 4) + 1
for d = 4, maxDepth, 2 do
  local iters = 2 ^ (maxDepth - d + 4) + 1
  for i = 1, iters do
    local t = BottomUpTree(d)
    check = check + ItemCheck(t)
  end
end
local dt = os.clock() - t0

print(string.format("TIME %.6f", dt))
print("RESULT " .. check)
