-- Pure-Lua helper definitions emitted into generated scripts and collected
-- into the project helpers module.  API: names, defs[name] = { deps, lines,
-- source, private }, emit_lines(used_names, indent), project_lines(), and
-- decorate(lines), which inserts helper requires after a module header.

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

define("number_raw", { "trim_from" }, [=[-- Numeric value for any input; the second result marks a blank input as zero.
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
end]=], 2, true)

define("to_number", { "number_raw" }, [=[local function to_number(value)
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
end]=], 3)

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

define("letter_of", { "to_number", "to_string" }, [=[local function letter_of(index, text)
  if type(index) ~= "number" then
    index = to_number(index)
  end
  if type(text) ~= "string" then
    text = to_string(text)
  end
  if index >= 1 and index < 9007199254740992 then
    local position = math.floor(index)
    if position <= #text then
      if #text == 1 then
        return text
      end
      return string.sub(text, position, position)
    end
  end
  return ""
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
    local na = tonumber(a)
    if na ~= nil and na == na then
      local nb = tonumber(b)
      if nb ~= nil and nb == nb then
        if na == nb then
          return 0
        end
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
  if a == b then
    return true
  end
  if type(a) == "number" and type(b) == "number" then
    return a ~= a and b ~= b
  end
  local na = tonumber(a)
  if na ~= nil and na == na then
    local nb = tonumber(b)
    if nb ~= nil and nb == nb then
      return na == nb
    end
  end
  return compare_values(a, b) == 0
end]=], 12)

define("neq", { "eq" }, [=[local function neq(a, b)
  return not eq(a, b)
end]=], 13)

define("lt", { "compare_values" }, [=[local function lt(a, b)
  if a == b then
    return false
  end
  if type(a) == "number" and type(b) == "number" then
    return a < b or (b ~= b and a == a)
  end
  local na = tonumber(a)
  if na ~= nil and na == na then
    local nb = tonumber(b)
    if nb ~= nil and nb == nb then
      return na < nb
    end
  end
  return compare_values(a, b) < 0
end]=], 14)

define("gt", { "compare_values" }, [=[local function gt(a, b)
  if a == b then
    return false
  end
  if type(a) == "number" and type(b) == "number" then
    return a > b or (a ~= a and b == b)
  end
  local na = tonumber(a)
  if na ~= nil and na == na then
    local nb = tonumber(b)
    if nb ~= nil and nb == nb then
      return na > nb
    end
  end
  return compare_values(a, b) > 0
end]=], 15)

define("le", { "compare_values" }, [=[local function le(a, b)
  if a == b then
    return true
  end
  if type(a) == "number" and type(b) == "number" then
    return a <= b or b ~= b
  end
  local na = tonumber(a)
  if na ~= nil and na == na then
    local nb = tonumber(b)
    if nb ~= nil and nb == nb then
      return na <= nb
    end
  end
  return compare_values(a, b) <= 0
end]=], 16)

define("ge", { "compare_values" }, [=[local function ge(a, b)
  if a == b then
    return true
  end
  if type(a) == "number" and type(b) == "number" then
    return a >= b or a ~= a
  end
  local na = tonumber(a)
  if na ~= nil and na == na then
    local nb = tonumber(b)
    if nb ~= nil and nb == nb then
      return na >= nb
    end
  end
  return compare_values(a, b) >= 0
end]=], 17)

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
    number = tonumber(value)
    if number == nil then
      number = to_number(value)
    end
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
    number = tonumber(value)
    if number == nil then
      number = to_number(value)
    end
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
    number = tonumber(value)
    if number == nil then
      number = to_number(value)
    end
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
    number = tonumber(value)
    if number == nil then
      number = to_number(value)
    end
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

define("list_index", { "to_number" }, [=[local function list_index(index, length, accept_all)
  if type(index) == "number" then
    if index ~= index then
      return nil
    end
    local position = math.floor(index)
    if position < 1 or position > length then
      return nil
    end
    return position
  end
  if index == "all" then
    if accept_all then
      return "all"
    end
    return nil
  elseif index == "last" then
    if length > 0 then
      return length
    end
    return nil
  elseif index == "random" or index == "any" then
    if length > 0 then
      return 1 + math.floor(math.random() * length)
    end
    return nil
  end
  local number = tonumber(index)
  if number == nil then
    number = to_number(index)
  elseif number ~= number then
    number = 0
  end
  index = math.floor(number)
  if index < 1 or index > length then
    return nil
  end
  return index
end]=], 27, true)

define("list_index_of", { "compare_values" }, [=[local function list_index_of(list, item)
  local length = #list
  if type(item) == "string" then
    local first = string.byte(item, 1)
    if first ~= nil and not ((first >= 48 and first <= 57) or first == 73 or
        first == 43 or first == 45 or first == 46 or first == 32 or
        (first >= 9 and first <= 13)) then
      local needle = string.lower(item)
      for i = 1, length do
        local value = list[i]
        if value == item then
          return i
        end
        if type(value) == "string" then
          local vfirst = string.byte(value, 1)
          if vfirst ~= nil and not ((vfirst >= 48 and vfirst <= 57) or vfirst == 73 or
              vfirst == 43 or vfirst == 45 or vfirst == 46 or vfirst == 32 or
              (vfirst >= 9 and vfirst <= 13)) then
            if string.lower(value) == needle then
              return i
            end
          elseif compare_values(value, item) == 0 then
            return i
          end
        elseif compare_values(value, item) == 0 then
          return i
        end
      end
      return 0
    end
  end
  for i = 1, length do
    local value = list[i]
    if value == item or compare_values(value, item) == 0 then
      return i
    end
  end
  return 0
end]=], 28)

define("list_item", { "list_index" }, [=[local function list_item(list, index)
  if type(list) == "table" then
    local number = tonumber(index)
    if number ~= nil then
      local position = math.floor(number)
      if position >= 1 and position <= #list then
        return list[position]
      end
      return ""
    end
  end
  local position = list_index(index, #list, false)
  if position == nil then
    return ""
  end
  return list[position]
end]=], 29)

define("list_set", { "list_index" }, [=[local function list_set(list, index, value)
  if type(list) == "table" then
    local number = tonumber(index)
    if number ~= nil then
      if number == number then
        local position = math.floor(number)
        if position >= 1 and position <= #list then
          list[position] = value
        end
      end
      return
    end
  end
  local position = list_index(index, #list, false)
  if position == nil then
    return
  end
  list[position] = value
end]=], 30)

define("list_delete_all", {}, [=[local function list_delete_all(list)
  for i = #list, 1, -1 do
    list[i] = nil
  end
end]=], 31)

define("list_remove", { "list_index" }, [=[local function list_remove(list, index)
  if type(index) == "number" and index == index then
    local position = math.floor(index)
    if position >= 1 and position <= #list then
      table.remove(list, position)
    end
    return
  end
  local position = list_index(index, #list, true)
  if position == nil then
    return
  elseif position == "all" then
    for i = #list, 1, -1 do
      list[i] = nil
    end
    return
  end
  table.remove(list, position)
end]=], 32)

define("list_contains", { "compare_values" }, [=[local function list_contains(list, item)
  local length = #list
  for i = 1, length do
    if list[i] == item then
      return true
    end
  end
  for i = 1, length do
    if compare_values(list[i], item) == 0 then
      return true
    end
  end
  return false
end]=], 33)

define("list_contents", { "to_string" }, [=[local function list_contents(list)
  local parts = {}
  local all_letters = true
  local length = #list
  for i = 1, length do
    local item = list[i]
    local kind = type(item)
    if all_letters and (kind ~= "string" or #item ~= 1) then
      all_letters = false
    end
    if kind == "string" then
      parts[i] = item
    else
      parts[i] = to_string(item)
    end
  end
  return table.concat(parts, all_letters and "" or " ")
end]=], 34)

define("list_add", {}, [=[local function list_add(list, item)
  local length = #list
  if length < 200000 then
    list[length + 1] = item
  end
end]=], 35)

define("list_delete", { "list_remove" }, [=[local list_delete = list_remove]=], 36)

define("list_insert", { "list_index" }, [=[local function list_insert(list, index, item)
  local length = #list
  local position
  if type(index) == "number" and index == index then
    position = math.floor(index)
    if position < 1 or position > length + 1 then
      return
    end
  else
    position = list_index(index, length + 1, false)
    if position == nil then
      return
    end
  end
  if position <= 200000 then table.insert(list, position, item) end
  if #list > 200000 then
    list[#list] = nil
  end
end]=], 37)

M.names = {
  "to_number", "to_string", "truthy", "join", "letter_of", "length", "contains",
  "eq", "neq", "lt", "gt", "le", "ge", "mod", "round",
  "sin", "cos", "tan", "asin", "acos", "atan",
  "list_index_of", "list_item", "list_set", "list_delete_all", "list_remove",
  "list_contains", "list_contents", "list_add", "list_delete", "list_insert",
}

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
  return out
end

local function skip_long_bracket(text, position)
  local index = position + 1
  local level = 0
  while string.sub(text, index, index) == "=" do
    level = level + 1
    index = index + 1
  end
  if string.sub(text, index, index) ~= "[" then
    return nil
  end
  local close = "]" .. string.rep("=", level) .. "]"
  local found = string.find(text, close, index + 1, true)
  if found == nil then
    return #text + 1
  end
  return found + #close
end

local function scan_bare_calls(text)
  local calls = {}
  local length = #text
  local index = 1
  local last_nonspace = nil
  local last_word = nil
  local function is_space(ch) return ch ~= "" and string.match(ch, "%s") ~= nil end
  local function is_ident_start(ch) return string.match(ch, "[A-Za-z_]") ~= nil end
  local function is_ident_char(ch) return string.match(ch, "[A-Za-z0-9_]") ~= nil end
  while index <= length do
    local ch = string.sub(text, index, index)
    if is_space(ch) then
      index = index + 1
    elseif ch == "-" and string.sub(text, index + 1, index + 1) == "-" then
      local long_start = index + 2
      if string.sub(text, long_start, long_start) == "[" then
        local after = skip_long_bracket(text, long_start)
        if after ~= nil then
          index = after
        else
          local newline = string.find(text, "\n", index + 2, true)
          index = newline ~= nil and newline + 1 or length + 1
        end
      else
        local newline = string.find(text, "\n", index + 2, true)
        index = newline ~= nil and newline + 1 or length + 1
      end
      last_nonspace = nil
      last_word = nil
    elseif ch == '"' or ch == "'" then
      local quote = ch
      index = index + 1
      while index <= length do
        local current = string.sub(text, index, index)
        if current == "\\" then
          index = index + 2
        elseif current == quote then
          index = index + 1
          break
        elseif current == "\n" then
          index = index + 1
          break
        else
          index = index + 1
        end
      end
      last_nonspace = quote
      last_word = nil
    elseif ch == "[" then
      local after = skip_long_bracket(text, index)
      if after ~= nil then
        index = after
        last_nonspace = "]"
        last_word = nil
      else
        index = index + 1
        last_nonspace = "["
        last_word = nil
      end
    elseif is_ident_start(ch) then
      local start = index
      index = index + 1
      while index <= length and is_ident_char(string.sub(text, index, index)) do
        index = index + 1
      end
      local word = string.sub(text, start, index - 1)
      local look = index
      while look <= length and is_space(string.sub(text, look, look)) do
        look = look + 1
      end
      if string.sub(text, look, look) == "(" and last_word ~= "function" and
          last_nonspace ~= "." and last_nonspace ~= ":" then
        calls[word] = true
      end
      last_word = word
      last_nonspace = "w"
    elseif string.match(ch, "[0-9]") then
      index = index + 1
      while index <= length and string.match(string.sub(text, index, index), "[0-9A-Fa-fxX%.]") do
        index = index + 1
      end
      last_nonspace = "0"
      last_word = nil
    elseif ch == "." and string.sub(text, index + 1, index + 1) == "." then
      local dots = string.sub(text, index + 2, index + 2) == "." and 3 or 2
      index = index + dots
      last_nonspace = ".."
      last_word = nil
    else
      index = index + 1
      last_nonspace = ch
      last_word = nil
    end
  end
  return calls
end

function M.project_lines()
  local out = { "-- Shared pure-Lua helpers for values, math, and lists.", "" }
  for _, line in ipairs(M.emit_lines(M.names, "")) do
    out[#out + 1] = line
  end
  out[#out + 1] = ""
  out[#out + 1] = "return {"
  for _, name in ipairs(M.names) do
    out[#out + 1] = "  " .. name .. " = " .. name .. ","
  end
  out[#out + 1] = "}"
  return out
end

local leading_insert_index = require("s2l_helper_decorate").leading_insert_index

function M.decorate(lines)
  if type(lines) ~= "table" then
    return lines
  end
  local copy = {}
  for i = 1, #lines do
    copy[i] = lines[i]
  end
  local calls = scan_bare_calls(table.concat(lines, "\n"))
  local used_names = {}
  for _, name in ipairs(M.names) do
    if calls[name] then
      used_names[#used_names + 1] = name
    end
  end
  if #used_names == 0 then
    return copy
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
