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
  for k in pairs(v) do
    if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then return false end
    if k > n then n = k end
  end
  if n == 0 then return false end
  for i = 1, n do
    if v[i] == nil then return false end
  end
  return true
end

local escapes = {
  ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f",
  ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t",
}

local quote_cache = {}

local function quote(s)
  local cached = quote_cache[s]
  if cached then return cached end
  local first = s:find('[%c"\\]')
  if not first then
    local result = '"' .. s .. '"'
    quote_cache[s] = result
    return result
  end
  local out = { '"' }
  local n = 1
  local i = 1
  local len = #s
  while true do
    if first > i then
      n = n + 1
      out[n] = s:sub(i, first - 1)
    end
    local c = s:sub(first, first)
    local esc = escapes[c]
    if esc then
      n = n + 1
      out[n] = esc
    else
      local b = c:byte()
      if b < 0x20 then
        n = n + 1
        out[n] = string.format("\\u%04x", b)
      else
        n = n + 1
        out[n] = c
      end
    end
    i = first + 1
    if i > len then break end
    first = s:find('[%c"\\]', i)
    if not first then
      n = n + 1
      out[n] = s:sub(i)
      break
    end
  end
  n = n + 1
  out[n] = '"'
  local result = table.concat(out)
  quote_cache[s] = result
  return result
end

local V15, V16, V17 = "%.15g", "%.16g", "%.17g"

local function number(v)
  if v ~= v or v == math.huge or v == -math.huge then
    error("cannot encode non-finite number", 0)
  end
  if math.type and math.type(v) == "integer" then
    return tostring(v)
  end
  if v % 1 == 0 and v >= -9007199254740992 and v <= 9007199254740992 then
    return string.format("%.1f", v)
  end
  local s = string.format(V15, v)
  if tonumber(s) == v then return s end
  s = string.format(V16, v)
  if tonumber(s) == v then return s end
  s = string.format(V17, v)
  if tonumber(s) == v then return s end
  return s
end

local function sorted_keys(t)
  local keys = {}
  local n = 0
  local all_strings = true
  for k in pairs(t) do
    if type(k) ~= "string" then all_strings = false end
    n = n + 1
    keys[n] = k
  end
  if all_strings then
    table.sort(keys)
  else
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  end
  return keys, n
end

local parts = {}
local count = 0
local line_pads, comma_pads, end_pads = {}, {}, {}

local function encode_value(v, indent, depth, seen)
  if v == M.null or v == nil then
    count = count + 1; parts[count] = "null"
    return
  end
  local tv = type(v)
  if tv == "string" then
    count = count + 1; parts[count] = quote(v)
    return
  end
  if tv == "number" then
    count = count + 1; parts[count] = number(v)
    return
  end
  if tv == "boolean" then
    count = count + 1; parts[count] = v and "true" or "false"
    return
  end
  if tv ~= "table" then error("cannot encode " .. tv, 0) end
  if seen[v] then error("cycle in JSON value", 0) end
  seen[v] = true
  local pad, cpad, endpad
  if indent then
    pad = line_pads[depth]
    if not pad then
      local spaces = string.rep(" ", (depth + 1) * 2)
      pad = "\n" .. spaces
      line_pads[depth] = pad
      cpad = ",\n" .. spaces
      comma_pads[depth] = cpad
      endpad = "\n" .. string.rep(" ", depth * 2)
      end_pads[depth] = endpad
    else
      cpad = comma_pads[depth]
      endpad = end_pads[depth]
    end
  end
  if is_array(v) then
    local len = #v
    if len == 0 then
      seen[v] = nil
      count = count + 1; parts[count] = "[]"
      return
    end
    count = count + 1; parts[count] = "["
    for i = 1, len do
      if i == 1 then
        if indent then count = count + 1; parts[count] = pad end
      else
        count = count + 1; parts[count] = indent and cpad or ","
      end
      local item = v[i]
      if item == M.null or item == nil then
        count = count + 1; parts[count] = "null"
      else
        local tv = type(item)
        if tv == "string" then
          count = count + 1; parts[count] = quote(item)
        elseif tv == "number" then
          count = count + 1; parts[count] = number(item)
        elseif tv == "boolean" then
          count = count + 1; parts[count] = item and "true" or "false"
        elseif tv == "table" then
          encode_value(item, indent, depth + 1, seen)
        else
          error("cannot encode " .. tv, 0)
        end
      end
    end
    if indent then count = count + 1; parts[count] = endpad end
    count = count + 1; parts[count] = "]"
  else
    local keys, kcount = sorted_keys(v)
    if kcount == 0 then
      seen[v] = nil
      count = count + 1; parts[count] = "{}"
      return
    end
    count = count + 1; parts[count] = "{"
    local sep = indent and ": " or ":"
    for i = 1, kcount do
      if i == 1 then
        if indent then count = count + 1; parts[count] = pad end
      else
        count = count + 1; parts[count] = indent and cpad or ","
      end
      local k = keys[i]
      count = count + 1; parts[count] = quote(type(k) == "string" and k or tostring(k)) .. sep
      local item = v[k]
      if item == M.null or item == nil then
        count = count + 1; parts[count] = "null"
      else
        local tv = type(item)
        if tv == "string" then
          count = count + 1; parts[count] = quote(item)
        elseif tv == "number" then
          count = count + 1; parts[count] = number(item)
        elseif tv == "boolean" then
          count = count + 1; parts[count] = item and "true" or "false"
        elseif tv == "table" then
          encode_value(item, indent, depth + 1, seen)
        else
          error("cannot encode " .. tv, 0)
        end
      end
    end
    if indent then count = count + 1; parts[count] = endpad end
    count = count + 1; parts[count] = "}"
  end
  seen[v] = nil
end

function M.encode(value, pretty)
  parts = {}
  count = 0
  encode_value(value, pretty and true or false, 0, {})
  return table.concat(parts, "", 1, count)
end

return M
