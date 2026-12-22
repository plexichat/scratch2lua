return function(deps)
local base = deps.base
local json = dofile(base .. "json.lua")
local null = json.null
local array = json.array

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

local function copy_scope(scope)
  local out = {}
  for k, v in pairs(scope or {}) do out[k] = v end
  return out
end

local function get_field(tbl, name)
  if not is_node(tbl) or tbl.kind ~= "table" then return nil end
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
  for _, f in ipairs(tbl.fields or {}) do
    if f.fkind == 0 then out[#out + 1] = f.value end
  end
  return out
end

local function keyed(tbl)
  local out = {}
  if not is_node(tbl) or tbl.kind ~= "table" then return out end
  for _, f in ipairs(tbl.fields or {}) do
    if f.fkind == 1 and f.key and f.key.kind == "str" then
      out[#out + 1] = { name = f.key.value, value = f.value }
    end
  end
  return out
end

local function numstr(v)
  if type(v) ~= "number" then return tostring(v) end
  if v ~= v then return "" end
  if v == math.floor(v) and v >= -9007199254740992 and v <= 9007199254740992 then
    return string.format("%d", v)
  end
  return tostring(v)
end

local function scratch_string(v)
  if v == nil or v == null then return "" end
  if v == true then return "true" end
  if v == false then return "false" end
  if type(v) == "number" then return numstr(v) end
  return tostring(v)
end

return {
  base = base, json = json, null = null, array = array,
  input_path = input_path, output_path = output_path,
  assets_dir = assets_dir, want_stats = want_stats,
  fail = fail, is_node = is_node, unparen = unparen, copy_scope = copy_scope,
  get_field = get_field,
  positional = positional, keyed = keyed, numstr = numstr,
  scratch_string = scratch_string,
}
end
