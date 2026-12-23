-- Shared pure-Lua helpers for values, math, and lists.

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

local function truthy(value)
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
end

local function join(a, b)
  if type(a) == "string" and type(b) == "string" then
    return a .. b
  end
  return to_string(a) .. to_string(b)
end

local function letter_of(index, text)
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
end

local function length(text)
  if type(text) == "string" then
    return #text
  end
  return #to_string(text)
end

local function contains(text, needle)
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
end

local function eq(a, b)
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
end

local function neq(a, b)
  return not eq(a, b)
end

local function lt(a, b)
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
end

local function gt(a, b)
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
end

local function le(a, b)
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
end

local function ge(a, b)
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
end

local function mod(a, b)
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
end

local function round(value)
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
    number = tonumber(value)
    if number == nil then
      number = to_number(value)
    end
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
    number = tonumber(value)
    if number == nil then
      number = to_number(value)
    end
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

local function list_index(index, length, accept_all)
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
end

local LIST_INDEX = setmetatable({}, { __mode = "k" })
local LIST_MT = {}
local LIST_INDEX_THRESHOLD = 32

local function list_keys(value)
  local kind = type(value)
  if kind == "string" then
    local first = string.byte(value, 1)
    if first == nil then return "", nil end
    if (first >= 48 and first <= 57) or first == 73 or first == 43 or first == 45 or
        first == 46 or first == 32 or (first >= 9 and first <= 13) then
      local number
      if first >= 48 and first <= 57 then
        number = tonumber(value)
      else
        local trimmed = trim_from(value, first)
        if trimmed == "" then return string.lower(value), nil end
        if trimmed == "Infinity" or trimmed == "+Infinity" then
          number = math.huge
        elseif trimmed == "-Infinity" then
          number = -math.huge
        else
          number = tonumber(trimmed)
        end
      end
      if number ~= nil and number == number then
        if number == 0 then number = 0 end
        if number == math.huge or number == -math.huge then
          return string.lower(value), number
        end
        return nil, number
      end
    end
    return string.lower(value), nil
  elseif kind == "number" then
    if value ~= value then return "nan", nil end
    if value == math.huge then return "infinity", math.huge end
    if value == -math.huge then return "-infinity", -math.huge end
    if value == 0 then return nil, 0 end
    return nil, value
  elseif kind == "boolean" then
    if value then return "true", 1 end
    return "false", 0
  elseif kind == "nil" then
    return "", nil
  end
  return nil, nil
end

local function list_index_add(state, key, index)
  local first = state.map[key]
  if first == nil then
    state.map[key] = index
  elseif index ~= first then
    local duplicates = state.dups[key]
    if duplicates == nil then
      duplicates = { [first] = true }
      state.dups[key] = duplicates
    end
    duplicates[index] = true
    if index < first then state.map[key] = index end
  end
end

local function list_index_remove(state, key, index)
  local first = state.map[key]
  if first == nil then return end
  local duplicates = state.dups[key]
  if duplicates == nil then
    if first == index then state.map[key] = nil end
    return
  end
  duplicates[index] = nil
  if first == index then
    local minimum = nil
    for candidate in pairs(duplicates) do
      if minimum == nil or candidate < minimum then minimum = candidate end
    end
    if minimum == nil then
      state.map[key] = nil
      state.dups[key] = nil
    else
      state.map[key] = minimum
    end
  end
end

local function list_index_build(list, length)
  local state = { map = {}, dups = {}, length = length, dirty = false }
  for index = 1, length do
    local text, number = list_keys(list[index])
    if text ~= nil then list_index_add(state, text, index) end
    if number ~= nil then list_index_add(state, number, index) end
  end
  LIST_INDEX[list] = state
  if getmetatable(list) == nil then setmetatable(list, LIST_MT) end
  return state
end

LIST_MT.__newindex = function(list, key, value)
  local state = LIST_INDEX[list]
  if state ~= nil and not state.dirty then
    if type(key) == "number" and key == math.floor(key) and key >= 1 then
      if key == state.length + 1 and value ~= nil then
        state.length = key
        local text, number = list_keys(value)
        if text ~= nil then list_index_add(state, text, key) end
        if number ~= nil then list_index_add(state, number, key) end
      else
        state.dirty = true
      end
    end
  end
  rawset(list, key, value)
end

local function list_index_lookup(list, item)
  local length = #list
  if length < LIST_INDEX_THRESHOLD then return nil end
  local state = LIST_INDEX[list]
  if state == nil or state.dirty or state.length ~= length then
    state = list_index_build(list, length)
  end
  local text, number = list_keys(item)
  if text == nil and number == nil then return nil end
  local first = nil
  if text ~= nil then first = state.map[text] end
  if number ~= nil then
    local candidate = state.map[number]
    if candidate ~= nil and (first == nil or candidate < first) then first = candidate end
  end
  if first == nil then return 0 end
  local value = list[first]
  if value == item then return first end
  local value_text, value_number = list_keys(value)
  if (text ~= nil and value_text == text) or (number ~= nil and value_number == number) then
    return first
  end
  state = list_index_build(list, length)
  first = nil
  if text ~= nil then first = state.map[text] end
  if number ~= nil then
    local candidate = state.map[number]
    if candidate ~= nil and (first == nil or candidate < first) then first = candidate end
  end
  if first == nil then return 0 end
  return first
end

local function list_index_append(list, index, value)
  local state = LIST_INDEX[list]
  if state == nil then return end
  if state.dirty or index ~= state.length + 1 or value == nil then
    state.dirty = true
    return
  end
  state.length = index
  local text, number = list_keys(value)
  if text ~= nil then list_index_add(state, text, index) end
  if number ~= nil then list_index_add(state, number, index) end
end

local function list_index_set(list, position, old_value, new_value)
  local state = LIST_INDEX[list]
  if state == nil or state.dirty then return end
  local old_text, old_number = list_keys(old_value)
  if new_value == nil then
    if old_text ~= nil then list_index_remove(state, old_text, position) end
    if old_number ~= nil then list_index_remove(state, old_number, position) end
    state.dirty = true
    return
  end
  local new_text, new_number = list_keys(new_value)
  if old_text ~= new_text then
    if old_text ~= nil then list_index_remove(state, old_text, position) end
    if new_text ~= nil then list_index_add(state, new_text, position) end
  end
  if old_number ~= new_number then
    if old_number ~= nil then list_index_remove(state, old_number, position) end
    if new_number ~= nil then list_index_add(state, new_number, position) end
  end
end

local function list_index_clear(list)
  LIST_INDEX[list] = nil
  if getmetatable(list) == LIST_MT then setmetatable(list, nil) end
end

local function list_index_dirty(list)
  local state = LIST_INDEX[list]
  if state ~= nil then state.dirty = true end
end

local function list_index_of(list, item)
  local indexed = list_index_lookup(list, item)
  if indexed ~= nil then
    return indexed
  end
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
end

local function list_item(list, index)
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
end

local function list_set(list, index, value)
  if type(list) == "table" then
    local number = tonumber(index)
    if number ~= nil then
      if number == number then
        local position = math.floor(number)
        if position >= 1 and position <= #list then
          list_index_set(list, position, list[position], value)
          rawset(list, position, value)
        end
      end
      return
    end
  end
  local position = list_index(index, #list, false)
  if position == nil then
    return
  end
  list_index_set(list, position, list[position], value)
  rawset(list, position, value)
end

local function list_delete_all(list)
  list_index_clear(list)
  for i = #list, 1, -1 do
    rawset(list, i, nil)
  end
end

local function list_remove(list, index)
  if type(index) == "number" and index == index then
    local position = math.floor(index)
    if position >= 1 and position <= #list then
      list_index_dirty(list)
      table.remove(list, position)
    end
    return
  end
  local position = list_index(index, #list, true)
  if position == nil then
    return
  elseif position == "all" then
    list_index_clear(list)
    for i = #list, 1, -1 do
      rawset(list, i, nil)
    end
    return
  end
  list_index_dirty(list)
  table.remove(list, position)
end

local function list_contains(list, item)
  local indexed = list_index_lookup(list, item)
  if indexed ~= nil then
    return indexed > 0
  end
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
end

local function list_contents(list)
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
end

local function list_add(list, item)
  local length = #list
  if length < 200000 then
    list_index_append(list, length + 1, item)
    rawset(list, length + 1, item)
  end
end

local list_delete = list_remove

local function list_insert(list, index, item)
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
  list_index_dirty(list)
  if position <= 200000 then table.insert(list, position, item) end
  if #list > 200000 then
    rawset(list, #list, nil)
  end
end

return {
  to_number = to_number,
  to_string = to_string,
  truthy = truthy,
  join = join,
  letter_of = letter_of,
  length = length,
  contains = contains,
  eq = eq,
  neq = neq,
  lt = lt,
  gt = gt,
  le = le,
  ge = ge,
  mod = mod,
  round = round,
  sin = sin,
  cos = cos,
  tan = tan,
  asin = asin,
  acos = acos,
  atan = atan,
  list_index_of = list_index_of,
  list_item = list_item,
  list_set = list_set,
  list_delete_all = list_delete_all,
  list_remove = list_remove,
  list_contains = list_contains,
  list_contents = list_contents,
  list_add = list_add,
  list_delete = list_delete,
  list_insert = list_insert,
}
