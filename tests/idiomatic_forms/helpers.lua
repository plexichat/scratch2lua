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
    if first == nil then
      return 0 / 0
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
  return string.format("%.17g", value)
end

local function nan_zero(value)
  if value ~= value then value = 0 end
  return value
end

local function to_string(value)
  local t = type(value)
  if t == "number" then
    return number_string(value)
  elseif t == "boolean" then
    return value and "true" or "false"
  elseif t == "nil" then
    return ""
  end
  return tostring(value)
end

local function truthy(value)
  return value ~= nil and value ~= false and value ~= 0 and value ~= ""
end

local function join(a, b)
  return to_string(a) .. to_string(b)
end

local function letter_of(index, text)
  local position = to_number(index)
  return string.sub(to_string(text), position, position)
end

local function length(text)
  return #to_string(text)
end

local function contains(text, needle)
  return string.find(to_string(text), to_string(needle), 1, true) ~= nil
end

local function compare_values(a, b)
  local n1 = tonumber(a)
  local n2 = tonumber(b)
  if n1 ~= nil and n2 ~= nil then
    if n1 == n2 then
      return 0
    end
    return n1 < n2 and -1 or 1
  end
  local s1 = to_string(a)
  local s2 = to_string(b)
  if s1 == s2 then
    return 0
  end
  return s1 < s2 and -1 or 1
end

local function eq(a, b)
  return compare_values(a, b) == 0
end

local function neq(a, b)
  return not eq(a, b)
end

local function lt(a, b)
  return compare_values(a, b) < 0
end

local function gt(a, b)
  return compare_values(a, b) > 0
end

local function gt_slow(a, b)
  return compare_values(a, b) > 0
end

if jit then
  jit.off(gt_slow)
end

local function gt_num(a, b)
  if type(b) == "number" then
    if a ~= a then
      return b == b
    end
    return a > b
  end
  if b == "" or b == nil then
    return true
  end
  if type(b) == "string" then
    local f = string.byte(b, 1)
    if f ~= nil and f >= 48 and f <= 57 then
      local s = string.byte(b, 2)
      if not (f == 48 and (s == 98 or s == 66 or s == 111 or s == 79 or s == 120 or s == 88)) then
        local nb = tonumber(b)
        if nb ~= nil then
          if a ~= a then
            return true
          end
          return a > nb
        end
      end
    end
  end
  return gt_slow(a, b)
end

local function le(a, b)
  return compare_values(a, b) <= 0
end

local function ge(a, b)
  return compare_values(a, b) >= 0
end

local function mod(a, b)
  local left = to_number(a)
  local right = to_number(b)
  if right == 0 then
    return 0 / 0
  end
  return left % right
end

local function round(value)
  local number = to_number(value)
  if number >= 0 then
    return math.floor(number + 0.5)
  end
  return math.ceil(number - 0.5)
end

local function to_fixed_10(value)
  return math.floor(value * 1e10 + 0.5) / 1e10
end

local function sin(value)
  return to_fixed_10(math.sin(to_number(value)))
end

local function cos(value)
  return to_fixed_10(math.cos(to_number(value)))
end

local function tan(value)
  return to_fixed_10(math.tan(to_number(value)))
end

local function asin(value)
  return math.asin(to_number(value))
end

local function acos(value)
  return math.acos(to_number(value))
end

local function atan(value)
  return math.atan(to_number(value))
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

local function list_index_state(list)
  local state = LIST_INDEX[list]
  if state == nil then
    state = { map = {}, dups = {}, length = #list, dirty = false }
    LIST_INDEX[list] = state
  end
  return state
end

LIST_MT.__newindex = function(list, key, value)
  local state = LIST_INDEX[list]
  if state ~= nil and not state.dirty then
    if type(key) == "number" and key == math.floor(key) and key >= 1 then
      if key == state.length + 1 and value ~= nil then
        state.length = key
      else
        state.dirty = true
      end
    end
  end
  rawset(list, key, value)
end

local function list_index_of(list, item)
  local state = list_index_state(list)
  if #list >= LIST_INDEX_THRESHOLD and not state.dirty then
    for i = 1, #list do
      if compare_values(list[i], item) == 0 then
        return i
      end
    end
    return 0
  end
  for i = 1, #list do
    if compare_values(list[i], item) == 0 then
      return i
    end
  end
  return 0
end

local function list_item(list, index)
  local position = list_index(index, #list, false)
  if position == nil then
    return ""
  end
  return list[position] or ""
end

local function list_set(list, index, value)
  local position = list_index(index, #list, false)
  if position == nil then
    return
  end
  rawset(list, position, value)
end

local function list_delete_all(list)
  for i = #list, 1, -1 do
    rawset(list, i, nil)
  end
  LIST_INDEX[list] = nil
end

local function list_remove(list, index)
  local position = list_index(index, #list, false)
  if position == nil then
    return
  end
  table.remove(list, position)
  LIST_INDEX[list] = nil
end

local function list_contains(list, item)
  return list_index_of(list, item) > 0
end

local function list_contents(list)
  local parts = {}
  for i = 1, #list do
    parts[i] = to_string(list[i])
  end
  return table.concat(parts, " ")
end

local function list_add(list, item)
  list[#list + 1] = item
end

local list_delete = list_remove

local function list_insert(list, index, item)
  local position = list_index(index, #list + 1, false)
  if position == nil then
    return
  end
  table.insert(list, position, item)
end

return {
  trim_from = trim_from,
  number_raw = number_raw,
  to_number = to_number,
  nan_zero = nan_zero,
  number_string = number_string,
  to_string = to_string,
  truthy = truthy,
  join = join,
  letter_of = letter_of,
  length = length,
  contains = contains,
  compare_values = compare_values,
  eq = eq,
  neq = neq,
  lt = lt,
  gt = gt,
  gt_num = gt_num,
  le = le,
  ge = ge,
  mod = mod,
  round = round,
  to_fixed_10 = to_fixed_10,
  sin = sin,
  cos = cos,
  tan = tan,
  asin = asin,
  acos = acos,
  atan = atan,
  list_index = list_index,
  list_index_state = list_index_state,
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
