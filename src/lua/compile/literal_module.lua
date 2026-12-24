-- Fast reader for generated flat scalar list modules (`return { ... }`).
-- Returns the item table, or nil when the file is not a plain scalar list so
-- the caller can fall back to the full parser.

return function(deps)
local M = {}

local NIL_SENTINEL = {}
local EMPTY_SENTINEL = {}

local ESCAPE_BYTE = {
  [92] = "\\", [34] = '"', [39] = "'", [110] = "\n", [114] = "\r",
  [116] = "\t", [97] = "\a", [98] = "\b", [102] = "\f", [118] = "\v",
}

local function decode_string(raw)
  if not raw:find("\\", 1, true) then return raw end
  local out = {}
  local n = 0
  local i = 1
  local len = #raw
  while i <= len do
    local bs = raw:find("\\", i, true)
    if not bs then
      n = n + 1
      out[n] = raw:sub(i)
      break
    end
    if bs > i then
      n = n + 1
      out[n] = raw:sub(i, bs - 1)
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
        while true do
          if next_bs and next_bs < j then next_bs = inner:find("\\", j, true) end
          local p = inner:find(quote_char, j, true)
          if not p then return nil end
          if next_bs and next_bs < p then
            local e = inner:byte(next_bs + 1)
            if e == nil or e == 10 or e == 13 then return nil end
            j = next_bs + 2
          else
            close = p
            break
          end
        end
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

function M.parse(path)
  local handle = io.open(path, "rb")
  if not handle then return nil end
  local src = handle:read("*a")
  handle:close()
  if not src or #src < 4096 then return nil end
  local inner = src:match("^%s*return%s*{(.*)}%s*$")
  if not inner then return nil end
  return parse_commas(inner) or parse_scanner(inner)
end

return M
end
