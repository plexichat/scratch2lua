-- Shared pure-Lua helpers for values, math, and lists.

local type = _G.type
local tonumber = _G.tonumber
local tostring = _G.tostring
local pairs = _G.pairs
local error = _G.error
local math = _G.math
local string = _G.string
local table = _G.table

local function trim_from(text, first)
  if first ~= 32 and (first < 9 or first > 13) then
    local last = string.byte(text, #text)
    if last ~= 32 and (last < 9 or last > 13) then
      return text
    end
  end
  local trimmed = string.gsub(text, "^%s+", "")
  return (string.gsub(trimmed, "%s+$", ""))
end

-- JavaScript's Number() accepts 0b/0o/0x literals with no sign and no
-- whitespace inside the digits; Lua's tonumber only knows 0x and accepts a
-- sign and hex floats, so radix literals are parsed here.
local function radix_prefix(text)
  local second = string.byte(text, 2); return string.byte(text, 1) == 48 and (second == 98 or second == 66 or second == 111 or second == 79 or second == 120 or second == 88)
end
local function decimal_number(value)
  local t = type(value); if t == "number" then return value end
  if t ~= "string" then return nil end
  local first = string.byte(value, 1); if first == nil or first < 48 or first > 57 then return nil end; if first == 48 then local second = string.byte(value, 2); if second == 98 or second == 66 or second == 111 or second == 79 or second == 120 or second == 88 then return nil end end; return tonumber(value)
end
local function parse_radix(text)
  local second = string.byte(text, 2)
  local base = (second == 98 or second == 66) and 2 or (second == 111 or second == 79) and 8 or 16
  local digits = string.gsub(string.sub(text, 3), "%s+$", ""); if digits == "" then return nil end
  local len = #digits; if base == 2 then if string.find(digits, "^[01]+$") == nil then return nil end; if len <= 53 then return tonumber(digits, 2) + 0.0 end elseif base == 8 then if string.find(digits, "^[0-7]+$") == nil then return nil end; if len <= 17 then return tonumber(digits, 8) + 0.0 end else if string.find(digits, "^[0-9a-fA-F]+$") == nil then return nil end; if len <= 13 then return tonumber(digits, 16) + 0.0 end end
  local value = 0.0
  for i = 1, len do
    local byte = string.byte(digits, i); local digit = byte >= 48 and byte <= 57 and byte - 48 or byte >= 97 and byte <= 102 and byte - 87 or byte >= 65 and byte <= 70 and byte - 55 or 99
    if digit >= base then return nil end; value = value * base + digit
  end
  return value
end

-- Numeric value for any input; the second result marks a blank input as zero.
local function number_raw(value)
  local t = type(value)
  if t == "number" then
    return value
  elseif t == "boolean" then
    return value and 1 or 0
  elseif t == "nil" then
    return 0, true
  elseif t == "string" then
    local first = string.byte(value, 1)
    if first == nil or not ((first >= 48 and first <= 57) or first == 73 or first == 43 or first == 45 or first == 46 or first == 32 or (first >= 9 and first <= 13)) then
      return 0 / 0
    end
    if first >= 48 and first <= 57 then
      if first == 48 then local second = string.byte(value, 2); if second == 98 or second == 66 or second == 111 or second == 79 or second == 120 or second == 88 then local number = parse_radix(value); return number ~= nil and number or 0 / 0 end end
      local number = tonumber(value); return number ~= nil and number or 0 / 0
    end
    local text = trim_from(value, first)
    if text == "" then
      return 0, true
    elseif text == "Infinity" or text == "+Infinity" then
      return math.huge
    elseif text == "-Infinity" then
      return -math.huge
    end
    if radix_prefix(text) then
      local number = parse_radix(text)
      return number ~= nil and number or 0 / 0
    end
    local sign = string.byte(text, 1)
    if (sign == 43 or sign == 45) and string.byte(text, 2) == 48 then
      local third = string.byte(text, 3)
      if third == 98 or third == 66 or third == 111 or third == 79 or third == 120 or third == 88 then return 0 / 0 end
    end
    local number = tonumber(text)
    if number ~= nil then return number end
    return 0 / 0
  end
  return 0 / 0
end

local to_number_slow
local function to_number(value)
  if type(value) == "number" then if value ~= value then return 0 end; return value end
  return to_number_slow(value)
end

local function to_fixed_10(value)
  if value ~= value then
    return 0 / 0
  end
  if value == math.huge or value == -math.huge then
    return value
  end
  if value >= 100000 or value <= -100000 then
    return tonumber(string.format("%.10f", value))
  end
  local scaled = value * 1e10
  local frac = scaled - math.floor(scaled)
  if frac > 0.4999 and frac < 0.5001 then
    return tonumber(string.format("%.10f", value))
  end
  local rounded
  if scaled >= 0 then
    rounded = math.floor(scaled + 0.5)
  else
    rounded = -math.floor(-scaled + 0.5)
  end
  return rounded / 1e10
end

local function sin(value)
  local number
  if type(value) == "number" then
    number = value
  else
    number = decimal_number(value); if number == nil then number = number_raw(value) end
    if number ~= number then number = to_number(value) end
  end
  if number ~= number then
    number = 0
  end
  return to_fixed_10(math.sin((math.pi * number) / 180))
end

local function cos(value)
  local number
  if type(value) == "number" then
    number = value
  else
    number = decimal_number(value); if number == nil then number = number_raw(value) end
    if number ~= number then number = to_number(value) end
  end
  if number ~= number then
    number = 0
  end
  return to_fixed_10(math.cos((math.pi * number) / 180))
end

local function tan(value)
  local number
  if type(value) == "number" then
    number = value
  else
    number = decimal_number(value); if number == nil then number = number_raw(value) end
    if number ~= number then number = to_number(value) end
  end
  if number ~= number then
    number = 0
  end
  local angle = math.fmod(number, 360)
  if angle == 90 or angle == -270 then
    return math.huge
  elseif angle == -90 or angle == 270 then
    return -math.huge
  end
  return to_fixed_10(math.tan((math.pi * angle) / 180))
end

local function asin(value)
  if type(value) ~= "number" or value ~= value then
    value = to_number(value)
  end
  return math.asin(value) * 180 / math.pi
end

local function acos(value)
  if type(value) ~= "number" or value ~= value then
    value = to_number(value)
  end
  return math.acos(value) * 180 / math.pi
end

local function atan(value)
  if type(value) ~= "number" or value ~= value then
    value = to_number(value)
  end
  return math.atan(value) * 180 / math.pi
end

to_number_slow = function(value)
  local t = type(value); if t == "boolean" then return value and 1 or 0 end
  if t == "string" then
    local number = decimal_number(value); if number then return number == number and number or 0 end
    number = number_raw(value); if number == number then return number end
  end
  return 0
end

return {
  sin = sin,
  cos = cos,
  tan = tan,
  asin = asin,
  acos = acos,
  atan = atan,
}
