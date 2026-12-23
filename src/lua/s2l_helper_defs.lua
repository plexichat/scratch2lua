-- Pure-Lua local helper definitions for generated modules.
--
-- The decompiler emits calls to these helpers instead of runtime operators
-- whose coercion rules differ.  Every definition is a plain local Lua
-- function with no references outside the Lua builtins (plus the other
-- local helpers emitted alongside it).
--
-- API:
--   names            array of the public helper names, in declaration order
--   defs[name]       { deps = { ... }, lines = { ... }, private = boolean? }
--   emit_lines(used_names, indent)
--                    returns the definitions for used_names (a set or array)
--                    and their dependencies, indented by indent
--   decorate(lines)  returns a copy of a module's lines with only the
--                    helpers it calls inserted after its header/leading
--                    comments, before its first code line

local M = {}

local definitions = {}
local EMIT_ORDER = {}

local function define(name, deps, source, order, private)
  definitions[name] = { deps = deps, source = source, private = private }
  if order ~= nil then EMIT_ORDER[order] = name end
end

define("_s2l_trim_from", {}, [=[local function _s2l_trim_from(text, first)
  if first ~= 32 and (first < 9 or first > 13) then
    local last = string.byte(text, #text)
    if last ~= 32 and (last < 9 or last > 13) then
      return text
    end
  end
  local trimmed = string.gsub(text, "^%s+", "")
  return (string.gsub(trimmed, "%s+$", ""))
end]=], 1, true)

define("_s2l_js_number_raw", { "_s2l_trim_from" }, [=[local function _s2l_js_number_raw(value)
  local t = type(value)
  if t == "number" then
    return value
  elseif t == "boolean" then
    return value and 1 or 0
  elseif t == "nil" then
    return 0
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
    local text = _s2l_trim_from(value, first)
    if text == "" then
      return 0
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

define("to_number", { "_s2l_js_number_raw" }, [=[local function to_number(value)
  local number = _s2l_js_number_raw(value)
  if number ~= number then
    return 0
  end
  return number
end]=], 3)

define("_s2l_js_number_string", {}, [=[local function _s2l_js_number_string(value)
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

  if magnitude < 1e21 and magnitude == math.floor(magnitude) then
    local integer = math.tointeger(magnitude)
    text = integer ~= nil and tostring(integer) or string.format("%.0f", magnitude)
  else
    for p = 1, 17 do
      local candidate = string.format("%." .. p .. "g", magnitude)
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

define("to_string", { "_s2l_js_number_string" }, [=[local function to_string(value)
  local t = type(value)
  if t == "string" then
    return value
  elseif t == "number" then
    return _s2l_js_number_string(value)
  elseif t == "boolean" then
    return value and "true" or "false"
  elseif t == "nil" then
    return "null"
  end
  error("to_string: cannot convert a " .. t .. " to a string", 2)
end]=], 5)

define("truthy", {}, [=[local function truthy(value)
  local t = type(value)
  if t == "boolean" then
    return value
  elseif t == "string" then
    if value == "" or value == "0" or string.lower(value) == "false" then
      return false
    end
    return true
  end
  if t == "number" then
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
  local position
  if type(index) == "number" then
    if index ~= index then
      return ""
    end
    position = index - 1
  else
    position = to_number(index) - 1
  end
  if type(text) ~= "string" then
    text = to_string(text)
  end
  if position < 0 or position >= #text then
    return ""
  end
  position = position // 1
  return string.sub(text, position + 1, position + 1)
end]=], 8)

define("length", { "to_string" }, [=[local function length(text)
  if type(text) == "string" then
    return #text
  end
  return #to_string(text)
end]=], 9)

define("contains", { "to_string" }, [=[local function contains(text, needle)
  return string.find(string.lower(to_string(text)), string.lower(to_string(needle)), 1, true) ~= nil
end]=], 10)

define("_s2l_is_blank", {}, [=[local function _s2l_is_blank(value)
  if value == nil then
    return true
  end
  return type(value) == "string" and string.match(value, "^%s*$") ~= nil
end]=], 11, true)

define("_s2l_compare_values", { "_s2l_js_number_raw", "_s2l_is_blank", "to_string" }, [=[local function _s2l_compare_values(a, b)
  if a == nil then
    a = ""
  end
  if b == nil then
    b = ""
  end
  if type(a) == "number" and type(b) == "number" and a == a and b == b then
    if a == b then
      return 0
    end
    return a < b and -1 or 1
  end
  local n1 = _s2l_js_number_raw(a)
  local n2 = _s2l_js_number_raw(b)
  if n1 == 0 and _s2l_is_blank(a) then
    n1 = 0 / 0
  elseif n2 == 0 and _s2l_is_blank(b) then
    n2 = 0 / 0
  end
  if n1 ~= n1 or n2 ~= n2 then
    local s1 = to_string(a)
    if string.find(s1, "%u") ~= nil then
      s1 = string.lower(s1)
    end
    local s2 = to_string(b)
    if string.find(s2, "%u") ~= nil then
      s2 = string.lower(s2)
    end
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
end]=], 12, true)

define("eq", { "_s2l_compare_values" }, [=[local function eq(a, b)
  if a == b then
    return true
  end
  local ta, tb = type(a), type(b)
  if ta == "number" then
    if a == a then
      if tb == "number" then
        return false
      elseif tb == "string" then
        local nb = tonumber(b)
        if nb ~= nil and nb == nb then
          return a == nb
        end
      end
    end
  elseif ta == "string" then
    if tb == "number" then
      if b == b then
        local na = tonumber(a)
        if na ~= nil and na == na then
          return na == b
        end
      end
    elseif tb == "string" then
      if #a == 1 and #b == 1 then
        local ba, bb = string.byte(a), string.byte(b)
        if ba == bb then
          return true
        end
        if ba >= 65 and ba <= 90 then
          ba = ba + 32
        end
        if bb >= 65 and bb <= 90 then
          bb = bb + 32
        end
        return ba == bb
      end
      local na = tonumber(a)
      if na ~= nil and na == na then
        local nb = tonumber(b)
        if nb ~= nil and nb == nb then
          return na == nb
        end
      end
    end
  end
  return _s2l_compare_values(a, b) == 0
end]=], 13)

define("neq", { "eq" }, [=[local function neq(a, b)
  return not eq(a, b)
end]=], 14)

define("lt", { "_s2l_compare_values" }, [=[local function lt(a, b)
  local ta = type(a)
  if ta == "number" then
    if a == a then
      local tb = type(b)
      if tb == "number" then
        if b == b then
          return a < b
        end
      elseif tb == "string" then
        local nb = tonumber(b)
        if nb ~= nil and nb == nb then
          return a < nb
        end
      end
    end
  elseif ta == "string" then
    local tb = type(b)
    if tb == "number" then
      if b == b then
        local na = tonumber(a)
        if na ~= nil and na == na then
          return na < b
        end
      end
    elseif tb == "string" then
      local na = tonumber(a)
      if na ~= nil and na == na then
        local nb = tonumber(b)
        if nb ~= nil and nb == nb then
          return na < nb
        end
      end
    end
  end
  return _s2l_compare_values(a, b) < 0
end]=], 15)

define("gt", { "_s2l_compare_values" }, [=[local function gt(a, b)
  local ta = type(a)
  if ta == "number" then
    if a == a then
      local tb = type(b)
      if tb == "number" then
        if b == b then
          return a > b
        end
      elseif tb == "string" then
        local nb = tonumber(b)
        if nb ~= nil and nb == nb then
          return a > nb
        end
      end
    end
  elseif ta == "string" then
    local tb = type(b)
    if tb == "number" then
      if b == b then
        local na = tonumber(a)
        if na ~= nil and na == na then
          return na > b
        end
      end
    elseif tb == "string" then
      local na = tonumber(a)
      if na ~= nil and na == na then
        local nb = tonumber(b)
        if nb ~= nil and nb == nb then
          return na > nb
        end
      end
    end
  end
  return _s2l_compare_values(a, b) > 0
end]=], 16)

define("le", { "_s2l_compare_values" }, [=[local function le(a, b)
  local ta = type(a)
  if ta == "number" then
    if a == a then
      local tb = type(b)
      if tb == "number" then
        if b == b then
          return a <= b
        end
      elseif tb == "string" then
        local nb = tonumber(b)
        if nb ~= nil and nb == nb then
          return a <= nb
        end
      end
    end
  elseif ta == "string" then
    local tb = type(b)
    if tb == "number" then
      if b == b then
        local na = tonumber(a)
        if na ~= nil and na == na then
          return na <= b
        end
      end
    elseif tb == "string" then
      local na = tonumber(a)
      if na ~= nil and na == na then
        local nb = tonumber(b)
        if nb ~= nil and nb == nb then
          return na <= nb
        end
      end
    end
  end
  return _s2l_compare_values(a, b) <= 0
end]=], 17)

define("ge", { "_s2l_compare_values" }, [=[local function ge(a, b)
  local ta = type(a)
  if ta == "number" then
    if a == a then
      local tb = type(b)
      if tb == "number" then
        if b == b then
          return a >= b
        end
      elseif tb == "string" then
        local nb = tonumber(b)
        if nb ~= nil and nb == nb then
          return a >= nb
        end
      end
    end
  elseif ta == "string" then
    local tb = type(b)
    if tb == "number" then
      if b == b then
        local na = tonumber(a)
        if na ~= nil and na == na then
          return na >= b
        end
      end
    elseif tb == "string" then
      local na = tonumber(a)
      if na ~= nil and na == na then
        local nb = tonumber(b)
        if nb ~= nil and nb == nb then
          return na >= nb
        end
      end
    end
  end
  return _s2l_compare_values(a, b) >= 0
end]=], 18)

define("mod", { "to_number" }, [=[local function mod(a, b)
  local number = to_number(a)
  local modulus = to_number(b)
  if modulus == 0 then
    return 0 / 0
  end
  local result = math.fmod(number + 0.0, modulus + 0.0)
  if result / modulus < 0 then
    result = result + modulus
  end
  return result
end]=], 19)

define("round", { "to_number" }, [=[local function round(value)
  local number = tonumber(value)
  if number == nil then
    number = to_number(value)
  elseif number ~= number then
    number = 0
  end
  if number == math.huge or number == -math.huge then
    return number
  end
  return math.floor(number + 0.5)
end]=], 20)

define("_s2l_to_fixed_10", {}, [=[local function _s2l_to_fixed_10(value)
  if value ~= value or value == math.huge or value == -math.huge or
      value >= 100000 or value <= -100000 then
    return tonumber(string.format("%.10f", value))
  end
  local scaled = value * 1e10
  local frac = scaled - scaled // 1
  if frac > 0.4999 and frac < 0.5001 then
    return tonumber(string.format("%.10f", value))
  end
  local rounded
  if scaled >= 0 then
    rounded = (scaled + 0.5) // 1
  else
    rounded = -((-scaled + 0.5) // 1)
  end
  return rounded / 1e10
end]=], 21, true)

define("sin", { "to_number", "_s2l_to_fixed_10" }, [=[local function sin(value)
  local number = tonumber(value)
  if number == nil then
    number = to_number(value)
  elseif number ~= number then
    number = 0
  end
  return _s2l_to_fixed_10(math.sin((math.pi * number) / 180))
end]=], 22)

define("cos", { "to_number", "_s2l_to_fixed_10" }, [=[local function cos(value)
  local number = tonumber(value)
  if number == nil then
    number = to_number(value)
  elseif number ~= number then
    number = 0
  end
  return _s2l_to_fixed_10(math.cos((math.pi * number) / 180))
end]=], 23)

define("tan", { "to_number", "_s2l_to_fixed_10" }, [=[local function tan(value)
  local number = tonumber(value)
  if number == nil then
    number = to_number(value)
  elseif number ~= number then
    number = 0
  end
  local angle = math.fmod(number, 360)
  if angle == 90 or angle == -270 then
    return math.huge
  elseif angle == -90 or angle == 270 then
    return -math.huge
  end
  return _s2l_to_fixed_10(math.tan((math.pi * angle) / 180))
end]=], 24)

define("asin", { "to_number" }, [=[local function asin(value)
  return math.asin(to_number(value)) * 180 / math.pi
end]=], 25)

define("acos", { "to_number" }, [=[local function acos(value)
  return math.acos(to_number(value)) * 180 / math.pi
end]=], 26)

define("atan", { "to_number" }, [=[local function atan(value)
  return math.atan(to_number(value)) * 180 / math.pi
end]=], 27)

define("_s2l_list_index", { "to_number" }, [=[local function _s2l_list_index(index, length, accept_all)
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
  index = math.floor(to_number(index))
  if index < 1 or index > length then
    return nil
  end
  return index
end]=], 28, true)

define("_s2l_list_remove_index", { "_s2l_list_index" }, [=[local function _s2l_list_remove_index(list, index)
  local position = _s2l_list_index(index, #list, true)
  if position == nil then
    return
  elseif position == "all" then
    for i = #list, 1, -1 do
      list[i] = nil
    end
    return
  end
  table.remove(list, position)
end]=], 29, true)

define("list_index_of", { "_s2l_compare_values" }, [=[local function list_index_of(list, item)
  for i = 1, #list do
    if _s2l_compare_values(list[i], item) == 0 then
      return i
    end
  end
  return 0
end]=], 30)

define("list_item", { "_s2l_list_index" }, [=[local function list_item(list, index)
  if type(list) == "table" and type(index) == "number" then
    if index ~= index then
      return ""
    end
    local position = index // 1
    if position >= 1 and position <= #list then
      return list[position]
    end
    return ""
  end
  local position = _s2l_list_index(index, #list, false)
  if position == nil then
    return ""
  end
  return list[position]
end]=], 31)

define("list_set", { "_s2l_list_index" }, [=[local function list_set(list, index, value)
  if type(list) == "table" and type(index) == "number" then
    if index == index then
      local position = index // 1
      if position >= 1 and position <= #list then
        list[position] = value
      end
    end
    return
  end
  local position = _s2l_list_index(index, #list, false)
  if position == nil then
    return
  end
  list[position] = value
end]=], 32)

define("list_delete_all", {}, [=[local function list_delete_all(list)
  for i = #list, 1, -1 do
    list[i] = nil
  end
end]=], 33)

define("list_remove", { "_s2l_list_remove_index" }, [=[local function list_remove(list, index)
  _s2l_list_remove_index(list, index)
end]=], 34)

define("list_contains", { "_s2l_compare_values" }, [=[local function list_contains(list, item)
  for i = 1, #list do
    if list[i] == item then
      return true
    end
  end
  for i = 1, #list do
    if _s2l_compare_values(list[i], item) == 0 then
      return true
    end
  end
  return false
end]=], 35)

define("list_contents", { "to_string" }, [=[local function list_contents(list)
  local all_letters = true
  for i = 1, #list do
    local item = list[i]
    if type(item) ~= "string" or #item ~= 1 then
      all_letters = false
      break
    end
  end
  local separator = all_letters and "" or " "
  local parts = {}
  for i = 1, #list do
    parts[i] = to_string(list[i])
  end
  return table.concat(parts, separator)
end]=], 36)

define("list_add", {}, [=[local function list_add(list, item)
  if #list < 200000 then
    list[#list + 1] = item
  end
end]=], 37)

define("list_delete", { "_s2l_list_remove_index" }, [=[local function list_delete(list, index)
  _s2l_list_remove_index(list, index)
end]=], 38)

define("list_insert", { "_s2l_list_index" }, [=[local function list_insert(list, index, item)
  local position = _s2l_list_index(index, #list + 1, false)
  if position == nil then
    return
  end
  if position > 200000 then
    return
  end
  table.insert(list, position, item)
  if #list > 200000 then
    list[#list] = nil
  end
end]=], 39)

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

local PUBLIC_SET = {}
for _, name in ipairs(M.names) do PUBLIC_SET[name] = true end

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
        out[#out + 1] = indent .. line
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
  local function is_space(ch)
    return ch ~= "" and string.match(ch, "%s") ~= nil
  end
  local function is_ident_start(ch)
    return string.match(ch, "[A-Za-z_]") ~= nil
  end
  local function is_ident_char(ch)
    return string.match(ch, "[A-Za-z0-9_]") ~= nil
  end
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
    else
      index = index + 1
      last_nonspace = ch
      last_word = nil
    end
  end
  return calls
end

local HEADER_PATTERN = [=[^local%s+[A-Za-z_][A-Za-z0-9_]*%s*=%s*require%s*%(%s*["']scratch["']%s*%)(.*)$]=]

local function is_header_line(line)
  local trimmed = string.match(line, "^%s*(.-)%s*$")
  if trimmed == "" then
    return true
  end
  if string.sub(trimmed, 1, 2) == "--" then
    return true
  end
  local rest = string.match(trimmed, HEADER_PATTERN)
  if rest ~= nil then
    if string.match(rest, "^%s*$") ~= nil or string.match(rest, "^%s*%-%-") ~= nil then
      return true
    end
  end
  return false
end

local function leading_insert_index(lines)
  local index = 1
  local long_close = nil
  while index <= #lines do
    local line = lines[index]
    if long_close ~= nil then
      local found = string.find(line, long_close, 1, true)
      if found == nil then
        index = index + 1
      else
        local rest = string.sub(line, found + #long_close)
        if string.match(rest, "^%s*$") ~= nil or string.match(rest, "^%s*%-%-") ~= nil then
          long_close = nil
          index = index + 1
        else
          break
        end
      end
    else
      local trimmed = string.match(line, "^%s*(.-)%s*$")
      if trimmed == "" then
        index = index + 1
      elseif string.sub(trimmed, 1, 2) == "--" then
        local after = string.sub(trimmed, 3)
        local equals, body = string.match(after, "^%[(=*)%[(.*)$")
        if equals ~= nil then
          local close = "]" .. equals .. "]"
          local found = string.find(body, close, 1, true)
          if found == nil then
            long_close = close
            index = index + 1
          else
            local tail = string.sub(body, found + #close)
            if string.match(tail, "^%s*$") ~= nil or string.match(tail, "^%s*%-%-") ~= nil then
              index = index + 1
            else
              break
            end
          end
        else
          index = index + 1
        end
      elseif is_header_line(line) then
        index = index + 1
      else
        break
      end
    end
  end
  return index
end

function M.decorate(lines)
  if type(lines) ~= "table" then
    return lines
  end
  local copy = {}
  for i = 1, #lines do
    copy[i] = lines[i]
  end
  local calls = scan_bare_calls(table.concat(lines, "\n"))
  local requested = {}
  local any = false
  for _, name in ipairs(M.names) do
    if calls[name] then
      requested[name] = true
      any = true
    end
  end
  if not any then
    return copy
  end
  local helper_lines = M.emit_lines(requested, "")
  if #helper_lines == 0 then
    return copy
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
