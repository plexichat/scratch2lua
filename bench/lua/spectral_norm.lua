-- Spectral norm (benchmarks game): float math, nested loops, sqrt.
local N = tonumber(arg and arg[1]) or 400

local function A(i, j)
  local ij = i + j
  return 1.0 / (ij * (ij + 1) / 2 + i + 1)
end

local function Av(x, y, n)
  for i = 1, n do
    local a = 0
    for j = 1, n do
      a = a + x[j] * A(i, j)
    end
    y[i] = a
  end
end

local function Atv(x, y, n)
  for i = 1, n do
    local a = 0
    for j = 1, n do
      a = a + x[j] * A(j, i)
    end
    y[i] = a
  end
end

local function AtAv(x, y, t, n)
  Av(x, t, n)
  Atv(t, y, n)
end

local n = N
local u = {}
local v = {}
local t = {}
for i = 1, n do u[i] = 1 end

local t0 = os.clock()
for i = 1, 10 do
  AtAv(u, v, t, n)
  AtAv(v, u, t, n)
end
local vBv, vv = 0, 0
for i = 1, n do
  local ui, vi = u[i], v[i]
  vBv = vBv + ui * vi
  vv = vv + vi * vi
end
local result = math.sqrt(vBv / vv)
local dt = os.clock() - t0

print(string.format("TIME %.6f", dt))
print(string.format("RESULT %.9f", result))
