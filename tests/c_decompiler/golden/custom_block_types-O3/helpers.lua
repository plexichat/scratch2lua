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
    if first == nil or not ((first >= 48 and first <= 57) or first == 73 or
        first == 43 or first == 45 or first == 46 or first == 32 or
        (first >= 9 and first <= 13)) then
      return 0 / 0
    end
    if first >= 48 and first <= 57 then
      local number = tonumber(value)
      return number ~= nil and number or 0 / 0
    end
    local text = trim_from(value, first)
    if text == "" then
      return 0, true
    elseif text == "Infinity" or text == "+Infinity" then
      return math.huge
    elseif text == "-Infinity" then
      return -math.huge
    end
    local number = tonumber(text)
    if number ~= nil then
      return number
    end
    return 0 / 0
  end
  return 0 / 0
end

local function to_number(value)
  local t = type(value)
  if t == "number" then
    return value == value and value or 0
  elseif t == "boolean" then
    return value and 1 or 0
  elseif t == "string" then
    local number = tonumber(value)
    if number ~= nil then
      return number == number and number or 0
    end
    number = number_raw(value)
    if number ~= number then
      return 0
    end
    return number
  end
  return 0
end

return {
  to_number = to_number,
}
