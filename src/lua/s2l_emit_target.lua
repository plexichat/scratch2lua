-- Data-file registry, literal extraction decisions, and costume/sound/
-- variable/list emission for a target.

local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local S = require("s2l_state")
local DATA_LIST_ITEMS = S.DATA_LIST_ITEMS
local DATA_STRING_BYTES = S.DATA_STRING_BYTES
local DATA_LITERAL_LINES = S.DATA_LITERAL_LINES
local util = require("s2l_util")
local lua_key = util.lua_key
local lua_number = util.lua_number
local lua_string = util.lua_string
local lua_value = util.lua_value
local ordered_values = util.ordered_values
local pad = util.pad
local sanitize_identifier = util.sanitize_identifier
local unique_identifier = util.unique_identifier

local M = {}

-- -- data files --------------------------------------------------------------

-- Literals too large to read in place are written to data/<name>.lua and
-- required from the script.  The registry is filled while emitting and flushed
-- by main(), so the file set depends only on the project, never on emit order.
local data_files = {}
local data_names = {}
local data_by_text = {}
local data_name_by_lines = setmetatable({}, { __mode = 'k' })

local function add_data(base, lines)
  local cached_name = data_name_by_lines[lines]
  if cached_name then return cached_name end
  local text = table.concat(lines, '\n')
  local existing = data_by_text[text]
  if existing then
    data_name_by_lines[lines] = existing
    return existing
  end
  local name = unique_identifier(sanitize_identifier(base, 'data'), data_names)
  data_by_text[text] = name
  data_name_by_lines[lines] = name
  data_files[#data_files + 1] = { name = name, text = text }
  return name
end

local function data_require(base, lines)
  return 'require("data.' .. add_data(base, lines) .. '")'
end

local function list_lines(values)
  local count = #values
  if count == 0 then return { 'return {', '}' } end
  local entries = {}
  local number_text = {}
  for i = 1, count do
    local value = values[i]
    local kind = type(value)
    local text
    if kind == 'string' then
      text = lua_string(value)
    elseif kind == 'number' then
      if value == value then
        text = number_text[value]
        if text == nil then
          text = lua_number(value)
          number_text[value] = text
        end
      else
        text = lua_number(value)
      end
    elseif kind == 'boolean' then
      text = value and 'true' or 'false'
    else
      text = lua_value(value)
    end
    entries[i] = text
  end
  return { 'return {', '  ' .. table.concat(entries, ',\n  ') .. ',', '}' }
end

local list_lines_cache = setmetatable({}, { __mode = 'k' })
local function list_lines_cached(items, values)
  if items ~= nil then
    local cached = list_lines_cache[items]
    if cached then return cached end
  end
  local lines = list_lines(values)
  if items ~= nil then list_lines_cache[items] = lines end
  return lines
end

local function string_lines(value)
  return { 'return ' .. lua_string(value) }
end

-- A literal is extracted when it is big enough that leaving it inline would
-- bury the surrounding code: many items, many bytes, or many emitted lines.
local list_needs_data_cache = setmetatable({}, { __mode = 'k' })
local function list_needs_data(values)
  local cached = list_needs_data_cache[values]
  if cached ~= nil then return cached end
  local result
  if #values >= DATA_LIST_ITEMS then
    result = true
  else
    local bytes = 0
    result = false
    for _, value in ipairs(values) do
      if type(value) == 'string' then
        if #value >= DATA_STRING_BYTES then result = true break end
        bytes = bytes + #value
      end
    end
    if not result then
      result = bytes >= DATA_STRING_BYTES or #values + 2 > DATA_LITERAL_LINES
    end
  end
  list_needs_data_cache[values] = result
  return result
end

local function string_needs_data(value)
  return #value >= DATA_STRING_BYTES
end


local function emit_costumes(costumes, depth, asset_dir)
  local p = pad(depth)
  if #costumes == 0 then return { p .. 'costumes = {},' } end
  local lines = { p .. 'costumes = {' }
  for _, costume in ipairs(costumes) do
    local fields = {
      'resolution = ' .. lua_number(costume.resolution),
      'cx = ' .. lua_number(costume.cx),
      'cy = ' .. lua_number(costume.cy),
    }
    if costume.w ~= nil then fields[#fields + 1] = 'w = ' .. lua_number(costume.w) end
    if costume.h ~= nil then fields[#fields + 1] = 'h = ' .. lua_number(costume.h) end
    local asset = costume.md5ext
    if asset_dir and asset ~= '' then asset = asset_dir .. '/' .. asset end
    lines[#lines + 1] = p .. '  { name = ' .. lua_string(costume.name) ..
      ', asset = ' .. lua_string(asset) .. ','
    lines[#lines + 1] = p .. '    ' .. table.concat(fields, ', ') .. ' },'
  end
  lines[#lines + 1] = p .. '},'
  return lines
end

local function emit_sounds(sounds, depth, asset_dir)
  local p = pad(depth)
  if #sounds == 0 then return { p .. 'sounds = {},' } end
  local lines = { p .. 'sounds = {' }
  for _, sound in ipairs(sounds) do
    local asset = sound.md5ext
    if asset_dir and asset ~= '' then asset = asset_dir .. '/' .. asset end
    lines[#lines + 1] = p .. '  { name = ' .. lua_string(sound.name) ..
      ', asset = ' .. lua_string(asset) .. ','
    local details = 'rate = ' .. lua_number(sound.rate) ..
      ', samples = ' .. lua_number(sound.samples)
    if type(sound.format) == 'string' and sound.format ~= '' then
      details = details .. ', format = ' .. lua_string(sound.format)
    end
    lines[#lines + 1] = p .. '    ' .. details .. ' },'
  end
  lines[#lines + 1] = p .. '},'
  return lines
end

local function variable_entry(variable)
  local key = lua_key(variable.lua_name or variable.name)
  local value = variable.value
  if type(value) == 'string' and string_needs_data(value) then
    return key .. ' = ' .. data_require(variable.lua_name or variable.name, string_lines(value))
  end
  return key .. ' = ' .. lua_value(value)
end

local function variable_groups(variables, depth)
  local p = pad(depth)
  local groups = {}
  for _, variable in ipairs(variables) do
    groups[#groups + 1] = { p .. variable_entry(variable) .. ',' }
  end
  return groups
end

local function emit_variables(variables, depth)
  local p = pad(depth)
  if #variables == 0 then return { p .. 'variables = {},' } end
  local entries = {}
  for _, variable in ipairs(variables) do entries[#entries + 1] = variable_entry(variable) end
  local inline = p .. 'variables = { ' .. table.concat(entries, ', ') .. ' },'
  if #inline <= 100 then
    local multiline = false
    for _, entry in ipairs(entries) do if string.find(entry, '\n', 1, true) then multiline = true end end
    if not multiline then return { inline } end
  end
  local lines = { p .. 'variables = {' }
  for _, group in ipairs(variable_groups(variables, depth + 1)) do
    for _, line in ipairs(group) do lines[#lines + 1] = line end
  end
  lines[#lines + 1] = p .. '},'
  return lines
end

local list_entries_cache = setmetatable({}, { __mode = 'k' })
local function list_groups(lists, depth)
  local p = pad(depth)
  local groups = {}
  for _, item in ipairs(lists) do
    local key = lua_key(item.lua_name or item.name)
    local values = item.items or {}
    if list_needs_data(values) then
      groups[#groups + 1] = { p .. key .. ' = ' ..
        data_require(item.lua_name or item.name, list_lines_cached(item.items, values)) .. ',' }
    else
      local entries = item.items and list_entries_cache[item.items]
      if entries == nil then
        entries = {}
        local n = 0
        for i = 1, #values do
          local value = values[i]
          local kind = type(value)
          n = n + 1
          if kind == 'string' then
            entries[n] = lua_string(value)
          elseif kind == 'number' then
            entries[n] = lua_number(value)
          else
            entries[n] = lua_value(value)
          end
        end
        if item.items then list_entries_cache[item.items] = entries end
      end
      local inline = #entries == 0 and '{}' or ('{ ' .. table.concat(entries, ', ') .. ' }')
      local single = p .. key .. ' = ' .. inline .. ','
      if #single <= 100 then
        groups[#groups + 1] = { single }
      else
        local lines = { p .. key .. ' = {' }
        for _, entry in ipairs(entries) do lines[#lines + 1] = p .. '  ' .. entry .. ',' end
        lines[#lines + 1] = p .. '},'
        groups[#groups + 1] = lines
      end
    end
  end
  return groups
end

local function emit_lists(lists, depth)
  local p = pad(depth)
  if #lists == 0 then return { p .. 'lists = {},' } end
  local lines = { p .. 'lists = {' }
  for _, group in ipairs(list_groups(lists, depth + 1)) do
    for _, line in ipairs(group) do lines[#lines + 1] = line end
  end
  lines[#lines + 1] = p .. '},'
  return lines
end

M.data_files = data_files
M.emit_costumes = emit_costumes
M.emit_sounds = emit_sounds
M.emit_variables = emit_variables
M.emit_lists = emit_lists
M.variable_groups = variable_groups
M.list_groups = list_groups

return M
