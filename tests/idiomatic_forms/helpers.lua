local function to_number(value)
  local number = tonumber(value)
  if number == nil then
    return 0
  end
  return number
end

local function truthy(value)
  return value ~= nil and value ~= false and value ~= 0 and value ~= ""
end

local function eq(a, b)
  return a == b
end

local function lt(a, b)
  return a < b
end

local function join(a, b)
  return tostring(a) .. tostring(b)
end

local function letter_of(index, text)
  local position = to_number(index)
  return string.sub(tostring(text), position, position)
end

local function list_item(list, index)
  return list[to_number(index)] or ""
end

local function list_set(list, index, value)
  list[to_number(index)] = value
end

local function list_delete_all(list)
  for i = #list, 1, -1 do
    list[i] = nil
  end
end

return {
  to_number = to_number,
  truthy = truthy,
  eq = eq,
  lt = lt,
  join = join,
  letter_of = letter_of,
  list_item = list_item,
  list_set = list_set,
  list_delete_all = list_delete_all,
}
