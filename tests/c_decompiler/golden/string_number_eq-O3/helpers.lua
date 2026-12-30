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

local NUMBER_FORMATS = {}
for precision = 1, 17 do
  NUMBER_FORMATS[precision] = "%." .. precision .. "g"
end

local function number_string(value)
  if value ~= value then
    return "NaN"
  elseif value == math.huge then
    return "Infinity"
  elseif value == -math.huge then
    return "-Infinity"
  elseif value == 0 then
    return "0"
  end

  local negative = value < 0
  local magnitude = math.abs(value)
  local text

  if magnitude < 1e16 and magnitude == math.floor(magnitude) then
    local integer = math.tointeger and math.tointeger(magnitude)
    text = integer ~= nil and tostring(integer) or string.format("%.0f", magnitude)
  else
    local start = magnitude < 2.2250738585072014e-308 and 1 or 15
    for precision = start, 17 do
      local candidate = string.format(NUMBER_FORMATS[precision], magnitude)
      if tonumber(candidate) == magnitude then
        text = candidate
        break
      end
    end
    if text == nil then
      text = string.format("%.17g", magnitude)
    end
    local mantissa, exponent = string.match(text, "^(.-)[eE]([-+]?%d+)$")
    if mantissa ~= nil then
      local exponent_number = tonumber(exponent)
      if exponent_number >= -6 and exponent_number <= 20 then
        local integer_part, fraction_part = string.match(mantissa, "^(%d+)%.?(%d*)$")
        if integer_part == nil then
          integer_part, fraction_part = "0", mantissa
        end
        local digits = integer_part .. fraction_part
        local point = #integer_part + exponent_number
        if point <= 0 then
          local zeros = string.rep("0", -point)
          text = "0." .. zeros .. digits
        elseif point >= #digits then
          text = digits .. string.rep("0", point - #digits)
        else
          text = string.sub(digits, 1, point) .. "." .. string.sub(digits, point + 1)
        end
        text = string.gsub(text, "(%..-)0+$", "%1")
        text = string.gsub(text, "%.$", "")
      else
        local sign = exponent_number >= 0 and "+" or "-"
        text = mantissa .. "e" .. sign .. tostring(math.abs(exponent_number))
      end
    end
  end

  if negative then
    return "-" .. text
  end
  return text
end

local function to_string(value)
  local t = type(value)
  if t == "string" then
    return value
  elseif t == "number" then
    return number_string(value)
  elseif t == "boolean" then
    return value and "true" or "false"
  elseif t == "nil" then
    return "null"
  end
  error("cannot convert a " .. t .. " to a string", 2)
end

local function compare_values(a, b)
  if a == nil then
    a = ""
  end
  if b == nil then
    b = ""
  end
  if a == b then
    return 0
  end
  if a == "" then
    return -1
  end
  if b == "" then
    return 1
  end
  local ta, tb = type(a), type(b)
  if ta == "string" or tb == "string" then
    local non_numeric = false
    if ta == "string" then
      local first = string.byte(a, 1)
      if not ((first >= 48 and first <= 57) or first == 73 or first == 43 or
          first == 45 or first == 46 or first == 32 or
          (first >= 9 and first <= 13)) then
        non_numeric = true
      end
    end
    if not non_numeric and tb == "string" then
      local first = string.byte(b, 1)
      if not ((first >= 48 and first <= 57) or first == 73 or first == 43 or
          first == 45 or first == 46 or first == 32 or
          (first >= 9 and first <= 13)) then
        non_numeric = true
      end
    end
    if non_numeric then
      local s1 = ta == "string" and a or to_string(a)
      local s2 = tb == "string" and b or to_string(b)
      s1 = string.lower(s1)
      s2 = string.lower(s2)
      if s1 < s2 then
        return -1
      elseif s1 > s2 then
        return 1
      end
      return 0
    end
  end
  if ta == "number" and tb == "number" then
    if a == a and b == b then
      return a < b and -1 or 1
    end
  else
    local na, blank_a = number_raw(a)
    if na == na and not (na == 0 and blank_a) then
      local nb, blank_b = number_raw(b)
      if nb == nb and not (nb == 0 and blank_b) then
        if na == nb then return 0 end
        return na < nb and -1 or 1
      end
    end
  end
  local n1, blank1 = number_raw(a)
  local n2, blank2 = number_raw(b)
  if n1 == 0 and blank1 then
    n1 = 0 / 0
  elseif n2 == 0 and blank2 then
    n2 = 0 / 0
  end
  if n1 ~= n1 or n2 ~= n2 then
    local s1 = string.lower(to_string(a))
    local s2 = string.lower(to_string(b))
    if s1 < s2 then
      return -1
    elseif s1 > s2 then
      return 1
    end
    return 0
  end
  if (n1 == math.huge and n2 == math.huge) or (n1 == -math.huge and n2 == -math.huge) then
    return 0
  end
  return n1 - n2
end

local function eq(a, b)
  if a == b then return true end; if b == "" or b == nil then return a == "" or a == nil end; if a == "" or a == nil then return false end
  local ta, tb = type(a), type(b)
  if ta == "number" and tb == "number" then return a ~= a and b ~= b end
  if ta == "number" and tb == "string" then local f = string.byte(b, 1); if f ~= nil and f >= 48 and f <= 57 then local s = string.byte(b, 2); if not (f == 48 and (s == 98 or s == 66 or s == 111 or s == 79 or s == 120 or s == 88)) then local nb = tonumber(b); if nb ~= nil then return a == nb end end end end
  if ta == "string" and tb == "number" then local f = string.byte(a, 1); if f ~= nil and f >= 48 and f <= 57 then local s = string.byte(a, 2); if not (f == 48 and (s == 98 or s == 66 or s == 111 or s == 79 or s == 120 or s == 88)) then local na = tonumber(a); if na ~= nil then return na == b end end end end
  local na = decimal_number(a); if na ~= nil and na == na then
    local nb = decimal_number(b); if nb ~= nil and nb == nb then return na == nb end
  end
  return compare_values(a, b) == 0
end

return {
  eq = eq,
}
