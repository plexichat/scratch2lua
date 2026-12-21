-- Minimal deterministic JSON writer for the C-hosted compiler.
local M = {}

M.null = setmetatable({}, { __tostring = function() return "null" end })
local array_mt = { __json_array = true }

function M.array(t)
  t = t or {}
  return setmetatable(t, array_mt)
end

local function is_array(v)
  local mt = getmetatable(v)
  if mt and mt.__json_array then return true end
  local n = 0
  local ok = true
  for k in pairs(v) do
    if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then ok = false end
    if type(k) == "number" and k > n then n = k end
  end
  if not ok then return false end
  for i = 1, n do
    if v[i] == nil then ok = false end
  end
  return ok and n > 0
end

local escapes = {
  ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f",
  ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t",
}

local function quote(s)
  local out = { '"' }
  for i = 1, #s do
    local c = s:sub(i, i)
    local esc = escapes[c]
    if esc then
      out[#out + 1] = esc
    elseif c:byte() < 0x20 then
      out[#out + 1] = string.format("\\u%04x", c:byte())
    else
      out[#out + 1] = c
    end
  end
  out[#out + 1] = '"'
  return table.concat(out)
end

local function number(v)
  if v ~= v or v == math.huge or v == -math.huge then
    error("cannot encode non-finite number", 0)
  end
  if math.type and math.type(v) == "integer" then
    return string.format("%d", v)
  end
  if v % 1 == 0 and v >= -9007199254740992 and v <= 9007199254740992 then
    return string.format("%.1f", v)
  end
  for precision = 15, 17 do
    local s = string.format("%." .. precision .. "g", v)
    if tonumber(s) == v then return s end
  end
  return string.format("%.17g", v)
end

local function sorted_keys(t)
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  return keys
end

local function encode(v, indent, depth, seen)
  if v == M.null or v == nil then return "null" end
  local tv = type(v)
  if tv == "string" then return quote(v) end
  if tv == "number" then return number(v) end
  if tv == "boolean" then return v and "true" or "false" end
  if tv ~= "table" then error("cannot encode " .. tv, 0) end
  if seen[v] then error("cycle in JSON value", 0) end
  seen[v] = true
  local pad = indent and string.rep(" ", (depth + 1) * 2) or ""
  local endpad = indent and string.rep(" ", depth * 2) or ""
  local out = {}
  if is_array(v) then
    if #v == 0 then
      seen[v] = nil
      return "[]"
    end
    out[#out + 1] = "["
    for i = 1, #v do
      if i > 1 then out[#out + 1] = "," end
      if indent then out[#out + 1] = "\n" .. pad end
      out[#out + 1] = encode(v[i], indent, depth + 1, seen)
    end
    if indent then out[#out + 1] = "\n" .. endpad end
    out[#out + 1] = "]"
  else
    local keys = sorted_keys(v)
    if #keys == 0 then
      seen[v] = nil
      return "{}"
    end
    out[#out + 1] = "{"
    for i, k in ipairs(keys) do
      if i > 1 then out[#out + 1] = "," end
      if indent then out[#out + 1] = "\n" .. pad end
      out[#out + 1] = quote(tostring(k))
      out[#out + 1] = indent and ": " or ":"
      out[#out + 1] = encode(v[k], indent, depth + 1, seen)
    end
    if indent then out[#out + 1] = "\n" .. endpad end
    out[#out + 1] = "}"
  end
  seen[v] = nil
  return table.concat(out)
end

function M.encode(value, pretty)
  return encode(value, pretty and true or false, 0, {})
end

return M
