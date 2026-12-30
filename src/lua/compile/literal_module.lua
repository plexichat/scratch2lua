-- Fast reader for generated flat scalar list modules (`return { ... }`).
-- Returns the item table, or nil when the file is not a plain scalar list so
-- the caller can fall back to the full parser.

return function(deps)
local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local M = {}

local NIL_SENTINEL = {}
local EMPTY_SENTINEL = {}

local ESCAPE_BYTE = {
  [92] = "\\", [34] = '"', [39] = "'", [110] = "\n", [114] = "\r",
  [116] = "\t", [97] = "\a", [98] = "\b", [102] = "\f", [118] = "\v",
}

local function decode_string(raw, quote_char)
  if not raw:find("\\", 1, true) then
    if quote_char and raw:find(quote_char, 1, true) then return nil end
    return raw
  end
  local out = {}
  local n = 0
  local i = 1
  local len = #raw
  while i <= len do
    local bs = raw:find("\\", i, true)
    if not bs then
      local seg = raw:sub(i)
      if quote_char and seg:find(quote_char, 1, true) then return nil end
      n = n + 1
      out[n] = seg
      break
    end
    if bs > i then
      local seg = raw:sub(i, bs - 1)
      if quote_char and seg:find(quote_char, 1, true) then return nil end
      n = n + 1
      out[n] = seg
    end
    local rep = ESCAPE_BYTE[raw:byte(bs + 1)]
    if rep == nil then return nil end
    n = n + 1
    out[n] = rep
    i = bs + 2
  end
  return table.concat(out)
end

local function parse_number(tok)
  local c = tok:byte(1)
  if c == 45 then
    if tok:byte(2) == 45 then return nil end
    if tok:find("[xXpP]") then return nil end
    local num = tonumber(tok:sub(2))
    if num == nil then return nil end
    return -num
  end
  if tok:find("[xXpP]") then return nil end
  return tonumber(tok)
end

local function trim_segment(seg)
  local s = seg:find("%S")
  if not s then return "" end
  local len = #seg
  local e = len
  while e >= s do
    local b = seg:byte(e)
    if b == 32 or b == 9 or b == 10 or b == 11 or b == 12 or b == 13 then e = e - 1 else break end
  end
  if s == 1 and e == len then return seg end
  return seg:sub(s, e)
end

local function parse_commas(inner)
  local items = {}
  local n = 0
  local tok_cache = {}
  local seg_cache = {}
  for seg in inner:gmatch("[^,]+") do
    local v = seg_cache[seg]
    if v == nil then
      local tok = trim_segment(seg)
      if tok == "" then
        v = EMPTY_SENTINEL
      else
        v = tok_cache[tok]
        if v == nil then
          local c = tok:byte(1)
          if c == 34 or c == 39 then
            if #tok < 2 or tok:byte(#tok) ~= c then return nil end
            local str = tok:sub(2, -2)
            if str:find("\\", 1, true) or str:find("[\r\n]") then return nil end
            if str:find(c == 34 and '"' or "'", 1, true) then return nil end
            v = str
          elseif c == 45 or (c >= 48 and c <= 57) then
            v = parse_number(tok)
            if v == nil then return nil end
          elseif tok == "true" then v = true
          elseif tok == "false" then v = false
          elseif tok == "nil" then v = NIL_SENTINEL
          else return nil end
          tok_cache[tok] = v
        end
      end
      seg_cache[seg] = v
    end
    if v ~= EMPTY_SENTINEL and v ~= NIL_SENTINEL then
      n = n + 1
      items[n] = v
    end
  end
  return items
end

-- Fast path for modules that are a plain list of double-quoted strings with
-- no escapes or CR bytes. Validates the surrounding punctuation before
-- returning, so anything unusual falls through to the full scanner.
local STR_MARK = "\1"

local function parse_string_list(inner)
  if inner:find("\\", 1, true) or inner:find("\r", 1, true)
      or inner:find(STR_MARK, 1, true) then
    return nil
  end
  local rest, count = inner:gsub('"[^"\n]*"', STR_MARK)
  if rest:find("[^" .. STR_MARK .. " \t\n,]") then return nil end
  if rest:find(STR_MARK .. "[^," .. STR_MARK .. "]*" .. STR_MARK) then return nil end
  local items = {}
  local n = 0
  for s in inner:gmatch('"([^"\n]*)"') do
    n = n + 1
    items[n] = s
  end
  if n ~= count then return nil end
  return items
end

-- Fast path for the generated one-scalar-per-line layout (`  value,`).
-- Any line that does not match that exact shape falls back to the scanner.
local function parse_line_list(inner)
  local items = {}
  local n = 0
  local tok_cache = {}
  local pos = 1
  local len = #inner
  local nil_mark = {}
  while pos <= len do
    local nl = inner:find("\n", pos, true)
    local e = nl and (nl - 1) or len
    local s = pos
    while s <= e do
      local b = inner:byte(s)
      if b == 32 or b == 9 or b == 13 then s = s + 1 else break end
    end
    if s <= e then
      local t = e
      while t >= s do
        local b = inner:byte(t)
        if b == 32 or b == 9 or b == 13 then t = t - 1 else break end
      end
      if inner:byte(t) ~= 44 then return nil end
      t = t - 1
      while t >= s do
        local b = inner:byte(t)
        if b == 32 or b == 9 or b == 13 then t = t - 1 else break end
      end
      if t < s then return nil end
      local c = inner:byte(s)
      local value
      if c == 34 or c == 39 then
        if inner:byte(t) ~= c then return nil end
        local raw = inner:sub(s + 1, t - 1)
        if raw:find("\r", 1, true) then return nil end
        local quote_char = c == 34 and '"' or "'"
        if raw:find("\\", 1, true) then
          value = decode_string(raw, quote_char)
          if value == nil then return nil end
        elseif raw:find(quote_char, 1, true) then
          return nil
        else
          value = raw
        end
      else
        local tok = inner:sub(s, t)
        local cached = tok_cache[tok]
        if cached ~= nil then
          if cached == nil_mark then value = nil else value = cached end
        else
          if c == 45 or (c >= 48 and c <= 57) then
            value = parse_number(tok)
            if value == nil then return nil end
          elseif tok == "true" then value = true
          elseif tok == "false" then value = false
          elseif tok == "nil" then value = nil_mark
          else return nil end
          tok_cache[tok] = value
          if value == nil_mark then value = nil end
        end
      end
      if value ~= nil then
        n = n + 1
        items[n] = value
      end
    end
    if not nl then break end
    pos = nl + 1
  end
  return items
end

local function parse_scanner(inner)
  local items = {}
  local n = 0
  local tok_cache = {}
  local pos = 1
  local len = #inner
  local next_bs = inner:find("\\", 1, true)
  local has_bs = next_bs ~= nil
  while true do
    while pos <= len do
      local b = inner:byte(pos)
      if b == 32 or b == 9 or b == 10 or b == 13 or b == 44 then pos = pos + 1 else break end
    end
    if pos > len then break end
    local s = pos
    local c = inner:byte(s)
    local value
    local next_pos
    if c == 34 or c == 39 then
      local quote_char = c == 34 and '"' or "'"
      local j = s + 1
      local close = nil
      if not has_bs then
        close = inner:find(quote_char, j, true)
        if not close then return nil end
      else
        local p = inner:find(quote_char, j, true)
        while p do
          if next_bs and next_bs < j then next_bs = inner:find("\\", j, true) end
          if not next_bs or next_bs >= p then
            close = p
            break
          end
          local e = inner:byte(next_bs + 1)
          if e == nil or e == 10 or e == 13 then return nil end
          j = next_bs + 2
          if j > p then p = inner:find(quote_char, j, true) end
        end
        if not close then return nil end
      end
      local raw = inner:sub(s + 1, close - 1)
      if raw:find("\n", 1, true) or raw:find("\r", 1, true) then return nil end
      value = decode_string(raw)
      if value == nil then return nil end
      next_pos = close + 1
    else
      local e = s
      while e <= len do
        local b = inner:byte(e)
        if b == 44 or b == 32 or b == 9 or b == 10 or b == 13 then break end
        e = e + 1
      end
      local tok = inner:sub(s, e - 1)
      next_pos = e
      local cached = tok_cache[tok]
      if cached ~= nil then
        value = cached
      else
        if c == 45 or (c >= 48 and c <= 57) then
          value = parse_number(tok)
          if value == nil then return nil end
        elseif tok == "true" then value = true
        elseif tok == "false" then value = false
        elseif tok == "nil" then value = NIL_SENTINEL
        else return nil end
        tok_cache[tok] = value
      end
      if value == NIL_SENTINEL then value = nil end
    end
    if value ~= nil then
      n = n + 1
      items[n] = value
    end
    while next_pos <= len do
      local b = inner:byte(next_pos)
      if b == 32 or b == 9 or b == 10 or b == 13 then next_pos = next_pos + 1 else break end
    end
    if next_pos <= len then
      if inner:byte(next_pos) ~= 44 then return nil end
      pos = next_pos + 1
    else
      break
    end
  end
  return items
end

local function is_space_byte(b)
  return b == 32 or b == 9 or b == 10 or b == 11 or b == 12 or b == 13
end

-- Equivalent to src:match("^%s*return%s*{(.*)}%s*$") without copying the
-- whole source string for the pattern engine.
local function extract_inner(src)
  local len = #src
  local i = 1
  while i <= len and is_space_byte(src:byte(i)) do i = i + 1 end
  if src:sub(i, i + 5) ~= "return" then return nil end
  i = i + 6
  while i <= len and is_space_byte(src:byte(i)) do i = i + 1 end
  if src:byte(i) ~= 123 then return nil end
  local open = i
  local j = len
  while j >= 1 and is_space_byte(src:byte(j)) do j = j - 1 end
  if src:byte(j) ~= 125 then return nil end
  return src:sub(open + 1, j - 1)
end

function M.parse(path)
  local handle = io.open(path, "rb")
  if not handle then return nil end
  local src = handle:read("*a")
  handle:close()
  if not src or #src < 4096 then return nil end
  local inner = extract_inner(src)
  if not inner then return nil end
  local items = parse_commas(inner)
  if items then return items end
  items = parse_string_list(inner)
  if items then return items end
  items = parse_line_list(inner)
  if items then return items end
  return parse_scanner(inner)
end

return M
end
