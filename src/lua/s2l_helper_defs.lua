-- Pure-Lua helper definitions emitted into generated scripts and collected
-- into the project helpers module.  API: names, defs[name] = { deps, lines,
-- source, private }, emit_lines(used_names, indent), project_lines(), and
-- decorate(lines), which inserts helper requires after a module header.

local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local M = {}

local definitions = {}
local EMIT_ORDER = {}

local function define(name, deps, source, order, private)
  definitions[name] = { deps = deps, source = source, private = private }
  if order ~= nil then EMIT_ORDER[order] = name end
end

define("trim_from", {}, [=[local function trim_from(text, first)
  if first ~= 32 and (first < 9 or first > 13) then
    local last = string.byte(text, #text)
    if last ~= 32 and (last < 9 or last > 13) then
      return text
    end
  end
  local trimmed = string.gsub(text, "^%s+", "")
  return (string.gsub(trimmed, "%s+$", ""))
end]=], 1, true)

define("number_raw", { "trim_from" }, [=[-- JavaScript's Number() accepts 0b/0o/0x literals with no sign and no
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
end]=], 2, true)

define("to_number_slow", { "number_raw" }, [=[to_number_slow = function(value)
  local t = type(value); if t == "boolean" then return value and 1 or 0 end
  if t == "string" then
    local number = decimal_number(value); if number then return number == number and number or 0 end
    number = number_raw(value); if number == number then return number end
  end
  return 0
end]=], 39, true)

define("to_number", { "to_number_slow" }, [=[local to_number_slow
local function to_number(value)
  if type(value) == "number" then if value ~= value then return 0 end; return value end
  return to_number_slow(value)
end]=], 3)

define("nan_zero", {}, [=[local function nan_zero(value)
  if value ~= value then value = 0 end
  return value
end]=], 45)

define("number_string", {}, [=[local NUMBER_FORMATS = {}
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
end]=], 4, true)

define("to_string", { "number_string" }, [=[local function to_string(value)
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
end]=], 5)

define("truthy", {}, [=[local function truthy(value)
  local t = type(value)
  if t == "boolean" then
    return value
  elseif t == "string" then
    if value == "" or value == "0" then
      return false
    elseif #value ~= 5 then
      return true
    end
    return string.lower(value) ~= "false"
  elseif t == "number" then
    return value ~= 0 and value == value
  end
  return value ~= nil
end]=], 6)

define("join", { "to_string" }, [=[local function join(a, b)
  if type(a) == "string" and type(b) == "string" then
    return a .. b
  end
  return to_string(a) .. to_string(b)
end]=], 7)

define("letter_of_slow", { "to_number", "to_string" }, [=[letter_of_slow = function(index, text)
  if type(index) ~= "number" then index = to_number(index) end; if type(text) ~= "string" then text = to_string(text) end
  if index >= 1 and index < 9007199254740992 then
    local position = math.floor(index)
    if position <= #text then
      if #text == 1 then return text end
      return string.sub(text, position, position)
    end
  end
  return ""
end]=], 40, true)

define("letter_of", { "letter_of_slow" }, [=[local letter_of_slow
local function letter_of(index, text)
  if type(index) == "number" and type(text) == "string" then
    if index >= 1 and index < 9007199254740992 then
      local position = math.floor(index)
      if position <= #text then return #text == 1 and text or string.sub(text, position, position) end
    end
    return ""
  end
  return letter_of_slow(index, text)
end]=], 8)

define("length", { "to_string" }, [=[local function length(text)
  if type(text) == "string" then
    return #text
  end
  return #to_string(text)
end]=], 9)

define("contains", { "to_string" }, [=[local function contains(text, needle)
  if type(text) ~= "string" then
    text = to_string(text)
  end
  if type(needle) ~= "string" then
    needle = to_string(needle)
  end
  if needle == "" or text == needle then
    return true
  end
  if #needle > #text then
    return false
  end
  return string.find(string.lower(text), string.lower(needle), 1, true) ~= nil
end]=], 10)

define("compare_values", { "number_raw", "to_string" }, [=[local function compare_values(a, b)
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
end]=], 11, true)

define("eq", { "compare_values" }, [=[local function eq(a, b)
  if a == b then return true end; if b == "" or b == nil then return a == "" or a == nil end; if a == "" or a == nil then return false end
  local ta, tb = type(a), type(b)
  if ta == "number" and tb == "number" then return a ~= a and b ~= b end
  if ta == "number" and tb == "string" then local f = string.byte(b, 1); if f ~= nil and f >= 48 and f <= 57 then local s = string.byte(b, 2); if not (f == 48 and (s == 98 or s == 66 or s == 111 or s == 79 or s == 120 or s == 88)) then local nb = tonumber(b); if nb ~= nil then return a == nb end end end end
  if ta == "string" and tb == "number" then local f = string.byte(a, 1); if f ~= nil and f >= 48 and f <= 57 then local s = string.byte(a, 2); if not (f == 48 and (s == 98 or s == 66 or s == 111 or s == 79 or s == 120 or s == 88)) then local na = tonumber(a); if na ~= nil then return na == b end end end end
  local na = decimal_number(a); if na ~= nil and na == na then
    local nb = decimal_number(b); if nb ~= nil and nb == nb then return na == nb end
  end
  return compare_values(a, b) == 0
end]=], 12)

define("neq", { "eq" }, [=[local function neq(a, b)
  return not eq(a, b)
end]=], 13)

define("lt_slow", { "compare_values" }, [=[lt_slow = function(a, b)
  if a == "" or a == nil then return b ~= nil and b ~= "" end; if b == "" or b == nil then return false end; local na = decimal_number(a); if na ~= nil and na == na then
    local nb = decimal_number(b); if nb ~= nil and nb == nb then return na < nb end
  end; return compare_values(a, b) < 0
end]=], 41, true)

define("lt", { "lt_slow" }, [=[local lt_slow
local function lt(a, b)
  if type(a) == "number" then if type(b) == "number" then if b ~= b then return a == a end; return a < b end; if b == "" or b == nil then return false end; if type(b) == "string" then local f = string.byte(b, 1); if f ~= nil and f >= 48 and f <= 57 then local s = string.byte(b, 2); if not (f == 48 and (s == 98 or s == 66 or s == 111 or s == 79 or s == 120 or s == 88)) then local nb = tonumber(b); if nb ~= nil then return a < nb end end end end end
  return lt_slow(a, b)
end]=], 14)

define("gt_slow", { "compare_values" }, [=[gt_slow = function(a, b)
  if b == "" or b == nil then return a ~= nil and a ~= "" end; if a == "" or a == nil then return false end; local na = decimal_number(a); if na ~= nil and na == na then
    local nb = decimal_number(b); if nb ~= nil and nb == nb then return na > nb end
  end; return compare_values(a, b) > 0
end
if jit then jit.off(gt_slow) end]=], 42, true)

define("gt", { "gt_slow" }, [=[local gt_slow
local function gt(a, b)
  if type(a) == "number" then if type(b) == "number" then if a ~= a then return b == b end; return a > b end; if b == "" or b == nil then return true end; if type(b) == "string" then local f = string.byte(b, 1); if f ~= nil and f >= 48 and f <= 57 then local s = string.byte(b, 2); if not (f == 48 and (s == 98 or s == 66 or s == 111 or s == 79 or s == 120 or s == 88)) then local nb = tonumber(b); if nb ~= nil then if a ~= a then return true end; return a > nb end end end end end
  return gt_slow(a, b)
end]=], 15)

define("le_slow", { "compare_values" }, [=[le_slow = function(a, b)
  if a == "" or a == nil then return true end; if b == "" or b == nil then return false end; local na = decimal_number(a); if na ~= nil and na == na then
    local nb = decimal_number(b); if nb ~= nil and nb == nb then return na <= nb end
  end; return compare_values(a, b) <= 0
end]=], 43, true)

define("le", { "le_slow" }, [=[local le_slow
local function le(a, b)
  if type(a) == "number" then if type(b) == "number" then if b ~= b then return true end; return a <= b end; if b == "" or b == nil then return false end; if type(b) == "string" then local f = string.byte(b, 1); if f ~= nil and f >= 48 and f <= 57 then local s = string.byte(b, 2); if not (f == 48 and (s == 98 or s == 66 or s == 111 or s == 79 or s == 120 or s == 88)) then local nb = tonumber(b); if nb ~= nil then return a <= nb end end end end end
  return le_slow(a, b)
end]=], 16)

define("ge_slow", { "compare_values" }, [=[ge_slow = function(a, b)
  if b == "" or b == nil then return true end; if a == "" or a == nil then return false end; local na = decimal_number(a); if na ~= nil and na == na then
    local nb = decimal_number(b); if nb ~= nil and nb == nb then return na >= nb end
  end; return compare_values(a, b) >= 0
end]=], 44, true)

define("ge", { "ge_slow" }, [=[local ge_slow
local function ge(a, b)
  if type(a) == "number" then if type(b) == "number" then if a ~= a then return true end; return a >= b end; if b == "" or b == nil then return true end; if type(b) == "string" then local f = string.byte(b, 1); if f ~= nil and f >= 48 and f <= 57 then local s = string.byte(b, 2); if not (f == 48 and (s == 98 or s == 66 or s == 111 or s == 79 or s == 120 or s == 88)) then local nb = tonumber(b); if nb ~= nil then if a ~= a then return true end; return a >= nb end end end end end
  return ge_slow(a, b)
end]=], 17)

define("gt_num", { "gt_slow" }, [=[local function gt_num(a, b)
  if type(b) == "number" then if a ~= a then return b == b end; return a > b end; if b == "" or b == nil then return true end
  if type(b) == "string" then local f = string.byte(b, 1); if f ~= nil and f >= 48 and f <= 57 then local s = string.byte(b, 2); if not (f == 48 and (s == 98 or s == 66 or s == 111 or s == 79 or s == 120 or s == 88)) then local nb = tonumber(b); if nb ~= nil then if a ~= a then return true end; return a > nb end end end end; return gt_slow(a, b)
end]=], 46)

define("mod", { "to_number" }, [=[local function mod(a, b)
  if type(a) ~= "number" or a ~= a then
    a = to_number(a)
  end
  if type(b) ~= "number" or b ~= b then
    b = to_number(b)
  end
  if b == 0 then
    return 0 / 0
  end
  local result = math.fmod(a + 0.0, b + 0.0)
  if result / b < 0 then
    result = result + b
  end
  return result
end]=], 18)

define("round", { "to_number" }, [=[local function round(value)
  local number
  if type(value) == "number" then
    number = value
  else
    number = decimal_number(value); if number == nil then number = number_raw(value) end
    if number ~= number then number = to_number(value) end
  end
  if number ~= number then
    number = 0
  elseif number == math.huge or number == -math.huge then
    return number
  end
  return math.floor(number + 0.5)
end]=], 19)

define("to_fixed_10", {}, [=[local function to_fixed_10(value)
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
end]=], 20, true)

define("sin", { "to_number", "to_fixed_10" }, [=[local function sin(value)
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
end]=], 21)

define("cos", { "to_number", "to_fixed_10" }, [=[local function cos(value)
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
end]=], 22)

define("tan", { "to_number", "to_fixed_10" }, [=[local function tan(value)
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
end]=], 23)

define("asin", { "to_number" }, [=[local function asin(value)
  if type(value) ~= "number" or value ~= value then
    value = to_number(value)
  end
  return math.asin(value) * 180 / math.pi
end]=], 24)

define("acos", { "to_number" }, [=[local function acos(value)
  if type(value) ~= "number" or value ~= value then
    value = to_number(value)
  end
  return math.acos(value) * 180 / math.pi
end]=], 25)

define("atan", { "to_number" }, [=[local function atan(value)
  if type(value) ~= "number" or value ~= value then
    value = to_number(value)
  end
  return math.atan(value) * 180 / math.pi
end]=], 26)

require("s2l_helper_defs_lists").install(define)

M.names = {
  "to_number", "nan_zero", "to_string", "truthy", "join", "letter_of", "length", "contains",
  "eq", "neq", "lt", "gt", "gt_num", "le", "ge", "mod", "round",
  "sin", "cos", "tan", "asin", "acos", "atan",
  "list_index_of", "list_item", "list_set", "list_delete_all", "list_remove",
  "list_contains", "list_contents", "list_add", "list_delete", "list_insert",
}

local HELPER_BY_LEN = {}
for _, name in ipairs(M.names) do
  local bucket = HELPER_BY_LEN[#name]
  if not bucket then
    bucket = {}
    HELPER_BY_LEN[#name] = bucket
  end
  bucket[name] = true
end

local function split_lines(source)
  local lines = {}
  local start = 1
  while true do
    local newline = string.find(source, "\n", start, true)
    if newline == nil then
      lines[#lines + 1] = string.sub(source, start)
      break
    end
    lines[#lines + 1] = string.sub(source, start, newline - 1)
    start = newline + 1
  end
  return lines
end

M.defs = {}
for name, def in pairs(definitions) do
  M.defs[name] = {
    deps = def.deps,
    lines = split_lines(def.source),
    source = def.source,
    private = def.private or false,
  }
end

local function add_needed(needed, name)
  if needed[name] or definitions[name] == nil then
    return
  end
  needed[name] = true
  for _, dep in ipairs(definitions[name].deps) do
    add_needed(needed, dep)
  end
end

local HELPER_PREAMBLE = {
  "local type = _G.type",
  "local tonumber = _G.tonumber",
  "local tostring = _G.tostring",
  "local pairs = _G.pairs",
  "local error = _G.error",
  "local math = _G.math",
  "local string = _G.string",
  "local table = _G.table",
}

function M.emit_lines(used_names, indent)
  indent = indent or ""
  local needed = {}
  if type(used_names) == "table" then
    for key, value in pairs(used_names) do
      if type(key) == "string" and value then
        add_needed(needed, key)
      elseif type(key) == "number" and type(value) == "string" then
        add_needed(needed, value)
      end
    end
  elseif type(used_names) == "string" then
    add_needed(needed, used_names)
  end
  local out = {}
  for _, name in ipairs(EMIT_ORDER) do
    if needed[name] then
      if #out > 0 then
        out[#out + 1] = ""
      end
      for _, line in ipairs(M.defs[name].lines) do
        if line == "" then
          out[#out + 1] = ""
        else
          out[#out + 1] = indent .. line
        end
      end
    end
  end
  if #out == 0 then return out end
  local result = {}
  for _, line in ipairs(HELPER_PREAMBLE) do
    result[#result + 1] = indent .. line
  end
  result[#result + 1] = ""
  for _, line in ipairs(out) do
    result[#result + 1] = line
  end
  return result
end

local function skip_long_bracket(text, position)
  local index = position + 1
  local level = 0
  while string.byte(text, index) == 61 do
    level = level + 1
    index = index + 1
  end
  if string.byte(text, index) ~= 91 then
    return nil
  end
  local close = "]" .. string.rep("=", level) .. "]"
  local found = string.find(text, close, index + 1, true)
  if found == nil then
    return #text + 1
  end
  return found + #close
end

local function find_spans(text)
  local spans = {}
  local n = #text
  local string_find = string.find
  local string_byte = string.byte
  local p_dq = string_find(text, '"', 1, true)
  local p_sq = string_find(text, "'", 1, true)
  local p_cm = string_find(text, '--', 1, true)
  local p_lb = string_find(text, '[', 1, true)
  local p_bs = string_find(text, '\\', 1, true)
  while true do
    local at = p_dq
    if p_sq and (not at or p_sq < at) then at = p_sq end
    if p_cm and (not at or p_cm < at) then at = p_cm end
    if p_lb and (not at or p_lb < at) then at = p_lb end
    if not at then break end
    local p
    if at == p_cm then
      local long_start = at + 2
      local after = nil
      if string_byte(text, long_start) == 91 then
        after = skip_long_bracket(text, long_start)
      end
      local span_end
      if after ~= nil then
        span_end = after - 1
      else
        local nl = string_find(text, '\n', at + 2, true)
        span_end = nl and (nl - 1) or n
      end
      spans[#spans + 1] = { at, span_end }
      p = span_end + 1
    elseif at == p_dq or at == p_sq then
      local quote = at == p_dq and '"' or "'"
      local j = at + 1
      while j <= n do
        local close = string_find(text, quote, j, true)
        if p_bs and p_bs < j then p_bs = string_find(text, '\\', j, true) end
        if p_bs and (not close or p_bs < close) then
          j = p_bs + 2
          p_bs = string_find(text, '\\', j, true)
        elseif close then
          j = close + 1
          break
        else
          j = n + 1
        end
      end
      spans[#spans + 1] = { at, j - 1 }
      p = j
    else
      local after = skip_long_bracket(text, at)
      if after ~= nil then
        spans[#spans + 1] = { at, after - 1 }
        p = after
      else
        p = at + 1
      end
    end
    if p_dq and p_dq < p then p_dq = string_find(text, '"', p, true) end
    if p_sq and p_sq < p then p_sq = string_find(text, "'", p, true) end
    if p_cm and p_cm < p then p_cm = string_find(text, '--', p, true) end
    if p_lb and p_lb < p then p_lb = string_find(text, '[', p, true) end
    if p_bs and p_bs < p then p_bs = string_find(text, '\\', p, true) end
  end
  return spans
end

local function scan_bare_calls_mode(text, wanted, counts)
  local calls = counts == nil and {} or nil
  local spans, span_index = nil, 1
  local length = #text
  local prev_was_function = false
  local prev_end = 0
  local remaining = 0
  if counts == nil then
    for _, bucket in pairs(wanted) do
      for _ in pairs(bucket) do remaining = remaining + 1 end
    end
  end
  local string_byte = string.byte
  local string_find = string.find
  for start_pos, name in string.gmatch(text, '()([tnjlcegmrsaf][A-Za-z0-9_]+)') do
    local name_len = #name
    local bucket = wanted[name_len]
    local is_function = name_len == 8 and name == 'function'
    if (bucket and bucket[name]) or is_function then
      local end_pos = start_pos + name_len - 1
      if spans == nil then spans = find_spans(text) end
      local span = spans[span_index]
      while span and span[2] < start_pos do
        span_index = span_index + 1
        span = spans[span_index]
      end
      if not (span and start_pos >= span[1]) then
        if bucket and bucket[name] then
          local look = end_pos + 1
          while look <= length do
            local c = string_byte(text, look)
            if c == 32 or (c >= 9 and c <= 13) then
              look = look + 1
            elseif c == 45 and string_byte(text, look + 1) == 45 then
              local nl = string_find(text, '\n', look + 2, true)
              if not nl then look = length + 1 break end
              look = nl + 1
            else
              break
            end
          end
          if look <= length and string_byte(text, look) == 40 then
            local blocked = false
            if prev_was_function then
              local gap_ok = true
              for k = prev_end + 1, start_pos - 1 do
                local c = string_byte(text, k)
                if c ~= 32 and (c < 9 or c > 13) then gap_ok = false; break end
              end
              if gap_ok then blocked = true end
            end
            if not blocked then
              local p = start_pos - 1
              while p >= 1 do
                local c = string_byte(text, p)
                if c == 32 or (c >= 9 and c <= 13) then p = p - 1 else break end
              end
              if p >= 1 then
                local c = string_byte(text, p)
                if c == 58 then
                  blocked = true
                elseif c == 46 then
                  local prev_span = spans[span_index - 1]
                  if not (prev_span and p >= prev_span[1] and p <= prev_span[2]) then
                    local before = p > 1 and string_byte(text, p - 1) or 0
                    if before ~= 46 and not (before >= 48 and before <= 57) then
                      blocked = true
                    end
                  end
                end
              end
            end
            if not blocked then
              if counts then
                counts[name] = (counts[name] or 0) + 1
              elseif not calls[name] then
                calls[name] = true
                remaining = remaining - 1
                if remaining == 0 then return calls end
              end
            end
          end
        end
        prev_was_function = is_function
        prev_end = end_pos
      end
    end
  end
  return counts or calls
end

local function scan_bare_calls(text, wanted)
  return scan_bare_calls_mode(text, wanted, nil)
end

function M.scan_bare_call_counts(text, wanted)
  return scan_bare_calls_mode(text, wanted, {})
end

M.find_spans = find_spans

M.helper_by_len = HELPER_BY_LEN

local helper_decorate = require("s2l_helper_decorate")
local leading_insert_index = helper_decorate.leading_insert_index

function M.project_lines(used_names)
  return helper_decorate.project_lines(M, used_names)
end

function M.decoration_lines(lines)
  if type(lines) ~= "table" then
    return 0
  end
  local text = table.concat(lines, "\n")
  if not string.find(text, '(', 1, true) then
    return 0
  end
  local calls = scan_bare_calls(text, HELPER_BY_LEN)
  local count = 0
  for _ in pairs(calls) do
    count = count + 1
  end
  if count == 0 then
    return 0
  end
  local at = leading_insert_index(lines)
  local extra = 0
  if at <= #lines and string.match(lines[at], "%S") ~= nil then
    extra = 1
  end
  return 1 + count + extra
end

function M.decorate(lines)
  if type(lines) ~= "table" then
    return lines
  end
  local text = table.concat(lines, "\n")
  if not string.find(text, '(', 1, true) then
    return lines
  end
  local calls = scan_bare_calls(text, HELPER_BY_LEN)
  local used_names = {}
  for name in pairs(calls) do
    used_names[#used_names + 1] = name
  end
  if #used_names == 0 then
    return lines
  end
  M.used_names = M.used_names or {}
  for _, name in ipairs(used_names) do
    M.used_names[name] = true
  end
  table.sort(used_names)
  local helper_lines = { 'local helpers = require("helpers")' }
  for _, name in ipairs(used_names) do
    helper_lines[#helper_lines + 1] = 'local ' .. name .. ' = helpers.' .. name
  end
  local at = leading_insert_index(lines)
  local result = {}
  for i = 1, at - 1 do
    result[#result + 1] = lines[i]
  end
  for _, line in ipairs(helper_lines) do
    result[#result + 1] = line
  end
  if at <= #lines and string.match(lines[at], "%S") ~= nil then
    result[#result + 1] = ""
  end
  for i = at, #lines do
    result[#result + 1] = lines[i]
  end
  return result
end

return M
