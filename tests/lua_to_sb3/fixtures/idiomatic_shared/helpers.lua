local function to_number(v) return v + 0 end
local function to_string(v) return tostring(v) end
local function join(a, b) return tostring(a) .. tostring(b) end
local function truthy(v) return v ~= 0 and v ~= "" end
local function mod(a, b) return a % b end
local function round(x) return math.floor(x + 0.5) end
local function eq(a, b) return a == b end
local function sin(x) return math.sin(math.rad(x)) end
local function list_add(list, item) list[#list + 1] = item end

return {
  to_number = to_number,
  to_string = to_string,
  join = join,
  truthy = truthy,
  mod = mod,
  round = round,
  eq = eq,
  sin = sin,
  list_add = list_add,
}
