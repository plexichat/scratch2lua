return function(deps)
local base = deps.base
local json = dofile(base .. "json.lua")
local null = json.null
local array = json.array
local type, tostring, tonumber = type, tostring, tonumber
local math_abs, math_floor, math_tointeger, math_huge = math.abs, math.floor, math.tointeger, math.huge
local string_format, string_rep = string.format, string.rep

local input_path = arg[1] or "<input>"
local output_path = arg[2] or "out.sb3"
local assets_dir = arg[3] and arg[3] ~= "--stats" and arg[3] or nil
local want_stats = false
for i = 1, #arg do if arg[i] == "--stats" then want_stats = true end end

local function fail(node, message)
  local line = node and node.line or 0
  error(string.format("%s:%d: %s", input_path, line, message), 0)
end

local function is_node(v) return type(v) == "table" and v.kind ~= nil end

local function unparen(expr)
  while is_node(expr) and expr.kind == "paren" do expr = expr.e end
  return expr
end

local function same_index_expr(a, b)
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  if a.kind ~= "index" or b.kind ~= "index" then return false end
  while true do
    if a == b then return true end
    if type(a) ~= "table" or type(b) ~= "table" then return false end
    local kind = a.kind
    if kind ~= b.kind then return false end
    if kind == "name" then return a.name == b.name end
    if kind ~= "index" then return false end
    local ka, kb = a.key, b.key
    if not (ka and kb and ka.kind == kb.kind and (ka.kind == "str" or ka.kind == "int")
        and ka.value == kb.value) then
      return false
    end
    a, b = a.obj, b.obj
  end
end

local function copy_scope(scope)
  local out = {}
  for k, v in pairs(scope or {}) do out[k] = v end
  return out
end

local function literal_node(value)
  if value == nil then return { kind = "nil", line = 1 } end
  if value == true then return { kind = "true", line = 1 } end
  if value == false then return { kind = "false", line = 1 } end
  if type(value) == "number" then
    if math.type and math.type(value) == "integer" then
      return { kind = "int", value = value, line = 1 }
    end
    return { kind = "num", value = value, line = 1 }
  end
  return { kind = "str", value = tostring(value), line = 1 }
end

local function materialize_literal(tbl)
  local value = tbl._literal_value
  if value == nil then return tbl end
  local fields = {}
  local n = 0
  local len = #value
  for i = 1, len do
    n = n + 1
    fields[n] = { fkind = 0, value = literal_node(value[i]) }
  end
  for k, v in pairs(value) do
    if type(k) ~= "number" or k < 1 or k % 1 ~= 0 or k > len then
      n = n + 1
      fields[n] = { fkind = 1, key = literal_node(k), value = literal_node(v) }
    end
  end
  tbl.fields = fields
  tbl._literal_value = nil
  return tbl
end

local function get_field(tbl, name)
  if not is_node(tbl) or tbl.kind ~= "table" then return nil end
  if tbl._literal_value ~= nil then materialize_literal(tbl) end
  local found = nil
  for _, f in ipairs(tbl.fields or {}) do
    if found == nil and f.fkind == 1 and f.key and f.key.kind == "str" and f.key.value == name then
      found = f.value
    end
  end
  return found
end

local function positional(tbl)
  local out = {}
  if not is_node(tbl) or tbl.kind ~= "table" then return out end
  if tbl._literal_value ~= nil then materialize_literal(tbl) end
  for _, f in ipairs(tbl.fields or {}) do
    if f.fkind == 0 then out[#out + 1] = f.value end
  end
  return out
end

local function keyed(tbl)
  local out = {}
  if not is_node(tbl) or tbl.kind ~= "table" then return out end
  if tbl._literal_value ~= nil then materialize_literal(tbl) end
  for _, f in ipairs(tbl.fields or {}) do
    if f.fkind == 1 and f.key and f.key.kind == "str" then
      out[#out + 1] = { name = f.key.value, value = f.value }
    end
  end
  return out
end

local G_FMTS = {}
for i = 1, 17 do G_FMTS[i] = "%." .. i .. "g" end
local num_cache = {}

local function numstr(v)
  if type(v) ~= "number" then return tostring(v) end
  v = v + 0.0
  if v ~= v then return "NaN" end
  if v == math_huge then return "Infinity" end
  if v == -math_huge then return "-Infinity" end
  if v == 0 then return "0" end
  local cached = num_cache[v]
  if cached then return cached end
  local negative = v < 0
  local magnitude = math_abs(v)
  local text
  if magnitude < 1e16 and magnitude == math_floor(magnitude) then
    local integer = math_tointeger and math_tointeger(magnitude)
    text = integer ~= nil and tostring(integer) or string_format("%.0f", magnitude)
  else
    local low, high = 1, 17
    while low <= high do
      local mid = (low + high) // 2
      local candidate = string_format(G_FMTS[mid], magnitude)
      if tonumber(candidate) == magnitude then
        text = candidate
        high = mid - 1
      else
        low = mid + 1
      end
    end
    if text == nil then text = string_format("%.17g", magnitude) end
    local mantissa, exponent = text:match("^(.-)[eE]([-+]?%d+)$")
    if mantissa ~= nil then
      local exponent_number = tonumber(exponent)
      if exponent_number >= -6 and exponent_number <= 20 then
        local integer_part, fraction_part = mantissa:match("^(%d+)%.?(%d*)$")
        if integer_part == nil then integer_part, fraction_part = "0", mantissa end
        local digits = integer_part .. fraction_part
        local point = #integer_part + exponent_number
        if point <= 0 then
          text = "0." .. string_rep("0", -point) .. digits
        elseif point >= #digits then
          text = digits .. string_rep("0", point - #digits)
        else
          text = digits:sub(1, point) .. "." .. digits:sub(point + 1)
        end
        text = text:gsub("(%..-)0+$", "%1")
        text = text:gsub("%.$", "")
      else
        local sign = exponent_number >= 0 and "+" or "-"
        text = mantissa .. "e" .. sign .. tostring(math_abs(exponent_number))
      end
    end
  end
  local out = negative and ("-" .. text) or text
  num_cache[v] = out
  return out
end

local function scratch_string(v)
  if v == nil or v == null then return "" end
  local tv = type(v)
  if tv == "string" then return v end
  if tv == "number" then return numstr(v) end
  if v == true then return "true" end
  if v == false then return "false" end
  return tostring(v)
end

return {
  base = base, json = json, null = null, array = array,
  input_path = input_path, output_path = output_path,
  assets_dir = assets_dir, want_stats = want_stats,
  fail = fail, is_node = is_node, unparen = unparen, same_index_expr = same_index_expr, copy_scope = copy_scope,
  get_field = get_field, literal_node = literal_node, materialize_literal = materialize_literal,
  positional = positional, keyed = keyed, numstr = numstr,
  scratch_string = scratch_string,
}
end
