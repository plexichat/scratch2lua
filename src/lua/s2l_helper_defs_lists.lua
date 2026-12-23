local M = {}

function M.install(define)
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

  define("list_index_state", { "trim_from" }, [=[local LIST_INDEX = setmetatable({}, { __mode = "k" })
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
end]=], 28, true)

  define("list_index_of", { "compare_values", "list_index_state" }, [=[local function list_index_of(list, item)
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
end]=], 29)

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
end]=], 30)

  define("list_set", { "list_index", "list_index_state" }, [=[local function list_set(list, index, value)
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
end]=], 31)

  define("list_delete_all", { "list_index_state" }, [=[local function list_delete_all(list)
  list_index_clear(list)
  for i = #list, 1, -1 do
    rawset(list, i, nil)
  end
end]=], 32)

  define("list_remove", { "list_index", "list_index_state" }, [=[local function list_remove(list, index)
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
end]=], 33)

  define("list_contains", { "compare_values", "list_index_state" }, [=[local function list_contains(list, item)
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
end]=], 34)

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
end]=], 35)

  define("list_add", { "list_index_state" }, [=[local function list_add(list, item)
  local length = #list
  if length < 200000 then
    list_index_append(list, length + 1, item)
    rawset(list, length + 1, item)
  end
end]=], 36)

  define("list_delete", { "list_remove" }, [=[local list_delete = list_remove]=], 37)

  define("list_insert", { "list_index", "list_index_state" }, [=[local function list_insert(list, index, item)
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
end]=], 38)
end

return M
