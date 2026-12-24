-- Minimal deterministic JSON writer for the C-hosted compiler.
local M = {}

local type, tostring, pairs, next, getmetatable, setmetatable = type, tostring, pairs, next, getmetatable, setmetatable
local error = error
local table_sort, table_concat = table.sort, table.concat
local string_rep, string_format, string_char = string.rep, string.format, string.char
local math_type, math_huge = math.type, math.huge

M.null = setmetatable({}, { __tostring = function() return "null" end })
local array_mt = { __json_array = true }

function M.array(t)
  t = t or {}
  return setmetatable(t, array_mt)
end

local function is_array_plain(v)
  local n = 0
  local count = 0
  for k in pairs(v) do
    if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then return false end
    count = count + 1
    if k > n then n = k end
  end
  return n > 0 and count == n
end

local escapes = {
  ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f",
  ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t",
}
for b = 0, 31 do
  local c = string_char(b)
  if not escapes[c] then escapes[c] = string_format("\\u%04x", b) end
end

local quote_cache = {}

local function quote(s)
  local cached = quote_cache[s]
  if cached then return cached end
  local result
  if not s:find('[%c"\\]') then
    result = '"' .. s .. '"'
  else
    result = '"' .. s:gsub('[%c"\\]', escapes) .. '"'
  end
  quote_cache[s] = result
  return result
end

local V15, V16, V17 = "%.15g", "%.16g", "%.17g"
local int_cache, float_cache = {}, {}

local function number(v)
  if v ~= v or v == math_huge or v == -math_huge then
    error("cannot encode non-finite number", 0)
  end
  if math_type and math_type(v) == "integer" then
    local cached = int_cache[v]
    if cached then return cached end
    local s = tostring(v)
    int_cache[v] = s
    return s
  end
  if v == 0 then
    return 1 / v < 0 and "-0.0" or "0.0"
  end
  local cached = float_cache[v]
  if cached then return cached end
  local s
  if v % 1 == 0 and v >= -9007199254740992 and v <= 9007199254740992 then
    s = string_format("%.1f", v)
  else
    s = string_format(V15, v)
    if tonumber(s) ~= v then
      s = string_format(V16, v)
      if tonumber(s) ~= v then
        s = string_format(V17, v)
      end
    end
  end
  float_cache[v] = s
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
  if n > 1 then
    if all_strings then
      if n == 2 then
        if keys[1] > keys[2] then keys[1], keys[2] = keys[2], keys[1] end
      else
        table_sort(keys)
      end
    elseif n == 2 then
      if tostring(keys[1]) > tostring(keys[2]) then keys[1], keys[2] = keys[2], keys[1] end
    else
      table_sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    end
  end
  return keys, n
end

local line_pads, comma_pads, end_pads = {}, {}, {}
local key_sep_pretty, key_sep_compact = {}, {}
local pad_key_pretty, sep_key_pretty = {}, {}
local null_value = M.null

local function encode_value(v, indent, depth, seen, parts, count)
  local qcache = quote_cache
  if v == null_value or v == nil then
    count = count + 1
    parts[count] = "null"
    return count
  end
  local tv = type(v)
  if tv == "string" then
    local q = qcache[v]
    if not q then q = quote(v) end
    count = count + 1
    parts[count] = q
    return count
  end
  if tv == "number" then
    count = count + 1
    parts[count] = number(v)
    return count
  end
  if tv == "boolean" then
    count = count + 1
    parts[count] = v and "true" or "false"
    return count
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
  local mt = getmetatable(v)
  local is_arr
  if mt == array_mt then
    is_arr = true
  elseif mt and mt.__json_array then
    is_arr = true
  elseif v[1] ~= nil then
    is_arr = is_array_plain(v)
  else
    is_arr = false
  end
  if is_arr then
    local len = #v
    if len == 0 then
      seen[v] = nil
      count = count + 1
      parts[count] = "[]"
      return count
    end
    count = count + 1
    parts[count] = "["
    local item_sep = indent and cpad or ","
    local prefix = indent and pad or nil
    local i = 1
    while i <= len do
      if prefix then count = count + 1; parts[count] = prefix end
      prefix = item_sep
      local item = v[i]
      if item == null_value or item == nil then
        local j = i + 1
        while j <= len and (v[j] == null_value or v[j] == nil) do j = j + 1 end
        local run = j - i
        if run > 1 then
          count = count + 1
          parts[count] = "null" .. string.rep(item_sep .. "null", run - 1)
        else
          count = count + 1
          parts[count] = "null"
        end
        i = j
      else
        local itv = type(item)
        if itv == "string" then
          local q = qcache[item]
          if not q then q = quote(item) end
          local j = i + 1
          while j <= len and v[j] == item do j = j + 1 end
          local run = j - i
          if run > 1 then
            count = count + 1
            parts[count] = q .. string.rep(item_sep .. q, run - 1)
          else
            count = count + 1
            parts[count] = q
          end
          i = j
        elseif itv == "number" then
          local q = number(item)
          local mt = math.type
          local it = mt and mt(item)
          local inv = item == 0 and (1 / item) or nil
          local j = i + 1
          while j <= len and v[j] == item and (not mt or mt(v[j]) == it)
              and (inv == nil or 1 / v[j] == inv) do
            j = j + 1
          end
          local run = j - i
          if run > 1 then
            count = count + 1
            parts[count] = q .. string.rep(item_sep .. q, run - 1)
          else
            count = count + 1
            parts[count] = q
          end
          i = j
        elseif itv == "boolean" then
          local q = item and "true" or "false"
          local j = i + 1
          while j <= len and v[j] == item do j = j + 1 end
          local run = j - i
          if run > 1 then
            count = count + 1
            parts[count] = q .. string.rep(item_sep .. q, run - 1)
          else
            count = count + 1
            parts[count] = q
          end
          i = j
        elseif itv == "table" then
          count = encode_value(item, indent, depth + 1, seen, parts, count)
          i = i + 1
        else
          error("cannot encode " .. itv, 0)
        end
      end
    end
    if indent then count = count + 1; parts[count] = endpad end
    count = count + 1
    parts[count] = "]"
    seen[v] = nil
    return count
  end
  local keys, kcount = sorted_keys(v)
  if kcount == 0 then
    seen[v] = nil
    count = count + 1
    parts[count] = "{}"
    return count
  end
  count = count + 1
  parts[count] = "{"
  local sep = indent and ": " or ":"
  local item_sep = indent and cpad or ","
  local kcache = indent and key_sep_pretty or key_sep_compact
  local prefix = indent and pad or nil
  local prefix_cache = nil
  if indent then
    prefix_cache = pad_key_pretty[depth]
    if not prefix_cache then prefix_cache = {}; pad_key_pretty[depth] = prefix_cache end
  end
  for i = 1, kcount do
    local k = keys[i]
    if indent then
      local pk = prefix_cache[k]
      if not pk then
        local ks = kcache[k]
        if not ks then
          local kstr = type(k) == "string" and k or tostring(k)
          local qk = qcache[kstr]
          if not qk then qk = quote(kstr) end
          ks = qk .. sep
          kcache[k] = ks
        end
        pk = prefix .. ks
        prefix_cache[k] = pk
      end
      count = count + 1
      parts[count] = pk
      prefix = item_sep
      prefix_cache = sep_key_pretty[depth]
      if not prefix_cache then prefix_cache = {}; sep_key_pretty[depth] = prefix_cache end
    else
      if prefix then count = count + 1; parts[count] = prefix end
      prefix = item_sep
      local ks = kcache[k]
      if not ks then
        local kstr = type(k) == "string" and k or tostring(k)
        local qk = qcache[kstr]
        if not qk then qk = quote(kstr) end
        ks = qk .. sep
        kcache[k] = ks
      end
      count = count + 1
      parts[count] = ks
    end
    local item = v[k]
    if item == null_value or item == nil then
      count = count + 1
      parts[count] = "null"
    else
      local itv = type(item)
      if itv == "string" then
        local q = qcache[item]
        if not q then q = quote(item) end
        count = count + 1
        parts[count] = q
      elseif itv == "number" then
        count = count + 1
        parts[count] = number(item)
      elseif itv == "boolean" then
        count = count + 1
        parts[count] = item and "true" or "false"
      elseif itv == "table" then
        count = encode_value(item, indent, depth + 1, seen, parts, count)
      else
        error("cannot encode " .. itv, 0)
      end
    end
  end
  if indent then count = count + 1; parts[count] = endpad end
  count = count + 1
  parts[count] = "}"
  seen[v] = nil
  return count
end

function M.encode(value, pretty)
  local parts = {}
  local count = encode_value(value, pretty and true or false, 0, {}, parts, 0)
  return table.concat(parts, "", 1, count)
end

return M
