-- Mandelbrot (benchmarks game): tight float loops, while, multiple assignment.
local N = tonumber(arg and arg[1]) or 400

local t0 = os.clock()
local sum = 0
for y = 0, N - 1 do
  local ci = 2 * y / N - 1
  for x = 0, N - 1 do
    local cr = 2 * x / N - 1.5
    local zr, zi = 0, 0
    local i = 0
    while i < 50 and zr * zr + zi * zi <= 4 do
      zr, zi = zr * zr - zi * zi + cr, 2 * zr * zi + ci
      i = i + 1
    end
    sum = sum + i
  end
end
local dt = os.clock() - t0

print(string.format("TIME %.6f", dt))
print("RESULT " .. sum)
