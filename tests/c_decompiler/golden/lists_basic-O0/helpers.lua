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

local function list_index_of(list, item)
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

local function list_contains(list, item)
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
  if position <= 200000 then table.insert(list, position, item) end
  if #list > 200000 then
    list[#list] = nil
  end
end

return {
  list_index_of = list_index_of,
  list_contains = list_contains,
  list_contents = list_contents,
  list_insert = list_insert,
}
