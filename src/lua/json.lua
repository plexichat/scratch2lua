-- Minimal deterministic JSON writer for the C-hosted compiler.
local M = {}

local type, tostring, pairs, next, getmetatable, setmetatable = type, tostring, pairs, next, getmetatable, setmetatable
local error = error
local table_sort, table_concat = table.sort, table.concat
local string_rep, string_format, string_char = string.rep, string.format, string.char
local math_type, math_huge = math.type, math.huge

M.null = setmetatable({}, { __tostring = function() return "null" end })
local null_value = M.null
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

local keys_pool = {}

local function sorted_keys(t, depth)
  local keys = keys_pool[depth]
  if not keys then
    keys = {}
    keys_pool[depth] = keys
  end
  local oldn = #keys
  local n = 0
  local all_strings = true
  for k in pairs(t) do
    if type(k) ~= "string" then all_strings = false end
    n = n + 1
    keys[n] = k
  end
  if oldn > n then
    for i = n + 1, oldn do keys[i] = nil end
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

local function array_kind(v, mt)
  if mt == array_mt or (mt and mt.__json_array) then return true end
  if v[1] == nil then return false end
  if v[2] == nil then return next(v, 1) == nil end
  if v[3] == nil then return next(v, 2) == nil end
  if v[4] == nil then return next(v, 3) == nil end
  return is_array_plain(v)
end

-- ---------------------------------------------------------------------------
-- Compact encoder (used for procedure mutation metadata)
-- ---------------------------------------------------------------------------

local key_sep_compact = {}

local function encode_compact_value(v, depth, seen, parts, count)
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
  if array_kind(v, getmetatable(v)) then
    local len = #v
    if len == 0 then
      seen[v] = nil
      count = count + 1
      parts[count] = "[]"
      return count
    end
    count = count + 1
    parts[count] = "["
    local i = 1
    while i <= len do
      if i > 1 then
        count = count + 1
        parts[count] = ","
      end
      local item = v[i]
      if item == null_value or item == nil then
        local j = i + 1
        while j <= len and (v[j] == null_value or v[j] == nil) do j = j + 1 end
        local run = j - i
        if run > 1 then
          count = count + 1
          parts[count] = "null" .. string_rep(",null", run - 1)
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
            parts[count] = q .. string_rep("," .. q, run - 1)
          else
            count = count + 1
            parts[count] = q
          end
          i = j
        elseif itv == "number" then
          local q = number(item)
          local mt = math_type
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
            parts[count] = q .. string_rep("," .. q, run - 1)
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
            parts[count] = q .. string_rep("," .. q, run - 1)
          else
            count = count + 1
            parts[count] = q
          end
          i = j
        elseif itv == "table" then
          count = encode_compact_value(item, depth + 1, seen, parts, count)
          i = i + 1
        else
          error("cannot encode " .. itv, 0)
        end
      end
    end
    count = count + 1
    parts[count] = "]"
    seen[v] = nil
    return count
  end
  local keys, kcount = sorted_keys(v, depth)
  if kcount == 0 then
    seen[v] = nil
    count = count + 1
    parts[count] = "{}"
    return count
  end
  count = count + 1
  parts[count] = "{"
  local kcache = key_sep_compact
  for i = 1, kcount do
    if i > 1 then
      count = count + 1
      parts[count] = ","
    end
    local k = keys[i]
    local ks = kcache[k]
    if not ks then
      local kstr = type(k) == "string" and k or tostring(k)
      local qk = qcache[kstr]
      if not qk then qk = quote(kstr) end
      ks = qk .. ":"
      kcache[k] = ks
    end
    count = count + 1
    parts[count] = ks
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
        count = encode_compact_value(item, depth + 1, seen, parts, count)
      else
        error("cannot encode " .. itv, 0)
      end
    end
  end
  count = count + 1
  parts[count] = "}"
  seen[v] = nil
  return count
end

-- ---------------------------------------------------------------------------
-- Pretty encoder (the project.json path)
-- ---------------------------------------------------------------------------

local line_pads, comma_pads, end_pads = {}, {}, {}
local open_arr, close_arr, close_obj = {}, {}, {}
local key_sep_pretty, open_key_pretty, sep_key_pretty = {}, {}, {}
local BLOCK_KEYS7 = { "fields", "inputs", "next", "opcode", "parent", "shadow", "topLevel" }
local BLOCK_KEYS8 = { "fields", "inputs", "mutation", "next", "opcode", "parent", "shadow", "topLevel" }
local block_pads = {}
local function block_prefixes(depth, pad, cpad)
  local cached = block_pads[depth]
  if cached then return cached end
  local function make(keys)
    local out = {}
    for i = 1, #keys do
      out[i] = (i == 1 and ("{" .. pad) or cpad) .. '"' .. keys[i] .. '": '
    end
    return out
  end
  cached = { make(BLOCK_KEYS7), make(BLOCK_KEYS8) }
  block_pads[depth] = cached
  return cached
end

local function encode_pretty_value(v, depth, seen, parts, count)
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
    local q
    if math_type and math_type(v) == "integer" then
      q = int_cache[v]
      if not q then q = tostring(v); int_cache[v] = q end
    else
      q = float_cache[v]
      if not q then q = number(v) end
    end
    count = count + 1
    parts[count] = q
    return count
  end
  if tv == "boolean" then
    count = count + 1
    parts[count] = v and "true" or "false"
    return count
  end
  if tv ~= "table" then error("cannot encode " .. tv, 0) end
  if seen then
    if seen[v] then error("cycle in JSON value", 0) end
    seen[v] = true
  end
  local pad = line_pads[depth]
  if not pad then
    local spaces = string_rep(" ", (depth + 1) * 2)
    pad = "\n" .. spaces
    line_pads[depth] = pad
    comma_pads[depth] = ",\n" .. spaces
    local endpad = "\n" .. string_rep(" ", depth * 2)
    end_pads[depth] = endpad
    open_arr[depth] = "[" .. pad
    close_arr[depth] = endpad .. "]"
    close_obj[depth] = endpad .. "}"
  end
  local cpad = comma_pads[depth]
  local mt = getmetatable(v)
  if mt and mt.__json_block and v.x == nil and v.y == nil
      and v.fields ~= nil and v.inputs ~= nil and v.next ~= nil
      and v.opcode ~= nil and v.parent ~= nil and v.shadow ~= nil
      and v.topLevel ~= nil then
    local has_mut = v.mutation ~= nil
    local keys = has_mut and BLOCK_KEYS8 or BLOCK_KEYS7
    local prefixes = block_prefixes(depth, pad, cpad)[has_mut and 2 or 1]
    for i = 1, #keys do
      local item = v[keys[i]]
      count = count + 1
      parts[count] = prefixes[i]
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
          local q
          if math_type and math_type(item) == "integer" then
            q = int_cache[item]
            if not q then q = tostring(item); int_cache[item] = q end
          else
            q = float_cache[item]
            if not q then q = number(item) end
          end
          count = count + 1
          parts[count] = q
        elseif itv == "boolean" then
          count = count + 1
          parts[count] = item and "true" or "false"
        elseif itv == "table" then
          count = encode_pretty_value(item, depth + 1, seen, parts, count)
        else
          error("cannot encode " .. itv, 0)
        end
      end
    end
    count = count + 1
    parts[count] = close_obj[depth]
    if seen then seen[v] = nil end
    return count
  end
  if array_kind(v, mt) then
    local len = #v
    if len == 0 then
      if seen then seen[v] = nil end
      count = count + 1
      parts[count] = "[]"
      return count
    end
    count = count + 1
    parts[count] = open_arr[depth]
    local prefix = nil
    local i = 1
    while i <= len do
      local item = v[i]
      if item == null_value or item == nil then
        local j = i + 1
        while j <= len and (v[j] == null_value or v[j] == nil) do j = j + 1 end
        local run = j - i
        if prefix then count = count + 1; parts[count] = prefix end
        count = count + 1
        parts[count] = "null"
        if run > 1 then
          count = count + 1
          parts[count] = string_rep(cpad .. "null", run - 1)
        end
        prefix = cpad
        i = j
      else
        local itv = type(item)
        if itv == "string" then
          local q = qcache[item]
          if not q then q = quote(item) end
          local j = i + 1
          while j <= len and v[j] == item do j = j + 1 end
          local run = j - i
          if prefix then count = count + 1; parts[count] = prefix end
          count = count + 1
          parts[count] = q
          if run > 1 then
            count = count + 1
            parts[count] = string_rep(cpad .. q, run - 1)
          end
          prefix = cpad
          i = j
        elseif itv == "number" then
          local q
          local it = math_type and math_type(item)
          if it == "integer" then
            q = int_cache[item]
            if not q then q = tostring(item); int_cache[item] = q end
          else
            q = float_cache[item]
            if not q then q = number(item) end
          end
          local inv = item == 0 and (1 / item) or nil
          local j = i + 1
          while j <= len and v[j] == item and (not math_type or math_type(v[j]) == it)
              and (inv == nil or 1 / v[j] == inv) do
            j = j + 1
          end
          local run = j - i
          if prefix then count = count + 1; parts[count] = prefix end
          count = count + 1
          parts[count] = q
          if run > 1 then
            count = count + 1
            parts[count] = string_rep(cpad .. q, run - 1)
          end
          prefix = cpad
          i = j
        elseif itv == "boolean" then
          local q = item and "true" or "false"
          local j = i + 1
          while j <= len and v[j] == item do j = j + 1 end
          local run = j - i
          if prefix then count = count + 1; parts[count] = prefix end
          count = count + 1
          parts[count] = q
          if run > 1 then
            count = count + 1
            parts[count] = string_rep(cpad .. q, run - 1)
          end
          prefix = cpad
          i = j
        elseif itv == "table" then
          if prefix then
            count = count + 1
            parts[count] = prefix
          end
          prefix = cpad
          count = encode_pretty_value(item, depth + 1, seen, parts, count)
          i = i + 1
        else
          error("cannot encode " .. itv, 0)
        end
      end
    end
    count = count + 1
    parts[count] = close_arr[depth]
    if seen then seen[v] = nil end
    return count
  end
  local keys, kcount = sorted_keys(v, depth)
  if kcount == 0 then
    if seen then seen[v] = nil end
    count = count + 1
    parts[count] = "{}"
    return count
  end
  local open_pc = open_key_pretty[depth]
  if not open_pc then open_pc = {}; open_key_pretty[depth] = open_pc end
  local sep_pc = sep_key_pretty[depth]
  if not sep_pc then sep_pc = {}; sep_key_pretty[depth] = sep_pc end
  local kcache = key_sep_pretty[depth]
  if not kcache then kcache = {}; key_sep_pretty[depth] = kcache end
  for i = 1, kcount do
    local k = keys[i]
    local pk
    if i == 1 then
      pk = open_pc[k]
      if not pk then
        local ks = kcache[k]
        if not ks then
          local kstr = type(k) == "string" and k or tostring(k)
          local qk = qcache[kstr]
          if not qk then qk = quote(kstr) end
          ks = qk .. ": "
          kcache[k] = ks
        end
        pk = "{" .. pad .. ks
        open_pc[k] = pk
      end
    else
      pk = sep_pc[k]
      if not pk then
        local ks = kcache[k]
        if not ks then
          local kstr = type(k) == "string" and k or tostring(k)
          local qk = qcache[kstr]
          if not qk then qk = quote(kstr) end
          ks = qk .. ": "
          kcache[k] = ks
        end
        pk = cpad .. ks
        sep_pc[k] = pk
      end
    end
    local item = v[k]
    count = count + 1
    parts[count] = pk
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
        local q
        if math_type and math_type(item) == "integer" then
          q = int_cache[item]
          if not q then q = tostring(item); int_cache[item] = q end
        else
          q = float_cache[item]
          if not q then q = number(item) end
        end
        count = count + 1
        parts[count] = q
      elseif itv == "boolean" then
        count = count + 1
        parts[count] = item and "true" or "false"
      elseif itv == "table" then
        count = encode_pretty_value(item, depth + 1, seen, parts, count)
      else
        error("cannot encode " .. itv, 0)
      end
    end
  end
  count = count + 1
  parts[count] = close_obj[depth]
  if seen then seen[v] = nil end
  return count
end

M.quote_string = quote

function M.encode(value, pretty, trusted)
  local parts = {}
  local count
  if pretty then
    local seen = nil
    if not trusted then seen = {} end
    count = encode_pretty_value(value, 0, seen, parts, 0)
  else
    count = encode_compact_value(value, 0, {}, parts, 0)
  end
  return table_concat(parts, "", 1, count)
end

return M
