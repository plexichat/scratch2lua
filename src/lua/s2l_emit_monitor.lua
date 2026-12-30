-- Monitor metadata emission for the decompiler's project.lua.

local util = require("s2l_util")
local lua_string = util.lua_string
local lua_number = util.lua_number
local pad = util.pad
local field_key = util.field_key
local project = require("s2l_project")
local parse_monitors = project.parse_monitors

local M = {}

local function build_monitor_keys(stage, sprites)
  local maps = {}
  local function add(target, name)
    if maps[name] ~= nil then return end
    local vars, lists = {}, {}
    local var_aliases, list_aliases = false, false
    for _, item in ipairs(target.variables or {}) do
      if item.id ~= nil then vars[item.id] = item.lua_name or item.name end
      if item.lua_name ~= nil and item.lua_name ~= item.name then var_aliases = true end
    end
    for _, item in ipairs(target.lists or {}) do
      if item.id ~= nil then lists[item.id] = item.lua_name or item.name end
      if item.lua_name ~= nil and item.lua_name ~= item.name then list_aliases = true end
    end
    maps[name] = { vars = vars, lists = lists,
      var_aliases = var_aliases, list_aliases = list_aliases }
  end
  add(stage, '')
  for _, sprite in ipairs(sprites) do add(sprite, sprite.name) end
  return maps
end

local function monitor_key(monitor, key_maps)
  if key_maps == nil then return nil end
  local opcode = monitor.opcode
  local is_var = opcode == 'data_variable'
  if not is_var and opcode ~= 'data_listcontents' then return nil end
  local map_name = monitor.sprite_name or ''
  local map = key_maps[map_name]
  local function item_key(entry)
    if entry == nil then return nil end
    if is_var then return entry.vars[monitor.id] end
    return entry.lists[monitor.id]
  end
  if map ~= nil then
    local key = item_key(map)
    if key ~= nil then
      if is_var then
        if map.var_aliases then return key end
      elseif map.list_aliases then
        return key
      end
      return nil
    end
  end
  local names = {}
  for name in pairs(key_maps) do names[#names + 1] = name end
  table.sort(names)
  for _, name in ipairs(names) do
    if name ~= map_name then
      local key = item_key(key_maps[name])
      if key ~= nil then return key end
    end
  end
  return nil
end

local function monitor_value_lua(value)
  local kind = type(value)
  if kind == 'string' then return lua_string(value) end
  if kind == 'number' then return lua_number(value) end
  if kind == 'boolean' then return value and 'true' or 'false' end
  if kind ~= 'table' then return nil end
  local parts = {}
  for i = 1, #value do
    local item = value[i]
    local item_kind = type(item)
    if item_kind == 'string' then
      parts[#parts + 1] = lua_string(item)
    elseif item_kind == 'number' then
      parts[#parts + 1] = lua_number(item)
    elseif item_kind == 'boolean' then
      parts[#parts + 1] = item and 'true' or 'false'
    else
      return nil
    end
  end
  if #parts == 0 then return '{}' end
  return '{ ' .. table.concat(parts, ', ') .. ' }'
end

local function emit_monitors(monitors, depth, key_maps)
  if #monitors == 0 then return {} end
  local p = pad(depth)
  local lines = { p .. 'monitors = {' }
  for _, monitor in ipairs(monitors) do
    local fields = {}
    fields[#fields + 1] = 'id = ' .. lua_string(monitor.id)
    fields[#fields + 1] = '["opcode"] = ' .. lua_string(monitor.opcode)
    local param_keys = {}
    for key in pairs(monitor.params) do param_keys[#param_keys + 1] = key end
    table.sort(param_keys)
    local param_parts = {}
    for _, key in ipairs(param_keys) do
      param_parts[#param_parts + 1] = field_key(key) .. ' = ' .. lua_string(monitor.params[key])
    end
    fields[#fields + 1] = 'params = { ' .. table.concat(param_parts, ', ') .. ' }'
    local value_text = monitor_value_lua(monitor.value)
    if value_text ~= nil then fields[#fields + 1] = 'value = ' .. value_text end
    local key = monitor_key(monitor, key_maps)
    if key ~= nil then fields[#fields + 1] = 'key = ' .. lua_string(key) end
    if monitor.sprite_name ~= nil then
      fields[#fields + 1] = 'sprite_name = ' .. lua_string(monitor.sprite_name)
    end
    fields[#fields + 1] = 'mode = ' .. lua_string(monitor.mode)
    if monitor.x ~= nil then fields[#fields + 1] = 'x = ' .. lua_number(monitor.x) end
    if monitor.y ~= nil then fields[#fields + 1] = 'y = ' .. lua_number(monitor.y) end
    fields[#fields + 1] = 'visible = ' .. (monitor.visible and 'true' or 'false')
    fields[#fields + 1] = 'width = ' .. lua_number(monitor.width)
    fields[#fields + 1] = 'height = ' .. lua_number(monitor.height)
    fields[#fields + 1] = 'slider_min = ' .. lua_number(monitor.slider_min)
    fields[#fields + 1] = 'slider_max = ' .. lua_number(monitor.slider_max)
    fields[#fields + 1] = 'is_discrete = ' .. (monitor.is_discrete and 'true' or 'false')
    lines[#lines + 1] = p .. '  { ' .. table.concat(fields, ', ') .. ' },'
  end
  lines[#lines + 1] = p .. '},'
  return lines
end

function M.emit_project_monitors(raw_monitors, stage, sprites, depth)
  local key_maps = build_monitor_keys(stage, sprites)
  return emit_monitors(parse_monitors(raw_monitors), depth, key_maps)
end

return M
