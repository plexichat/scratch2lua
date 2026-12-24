-- Hat naming, event-prefix emission, and script grouping by hat kind.

local util = require("s2l_util")
local sanitize_identifier = util.sanitize_identifier
local emit_expr = require("s2l_emit_expr").emit_expr

local M = {}

local HAT_EVENTS = {
  when_key_pressed = { when = 'key_pressed', fields = { { key = 'key', index = 1 } } },
  when_broadcast = { when = 'broadcast', fields = { { key = 'message', index = 1 } } },
  when_this_sprite_clicked = { when = 'clicked' },
  when_stage_clicked = { when = 'stage_clicked' },
  when_backdrop_switches_to = { when = 'backdrop_switches_to', fields = { { key = 'name', index = 1 } } },
  when_greater_than = { when = 'greater_than', fields = { { key = 'what', index = 1 }, { key = 'value', index = 2 } } },
  when_touching = { when = 'touching', fields = { { key = 'object', index = 1 } } },
  when_cloned = { when = 'clone' },
}

local function literal_string(arg)
  if type(arg) == 'table' and arg.k == 'lit' and type(arg.value) == 'string' then
    return arg.value
  end
  return nil
end

local function script_function_name(script)
  local first = script.args and script.args[1]
  local hat = script.hat
  if hat == 'when_green_flag' then return 'when_green_flag' end
  if hat == 'when_key_pressed' then
    local key = literal_string(first)
    if key then return sanitize_identifier('when_key_' .. key, 'when_key_pressed') end
    return 'when_key_pressed'
  end
  if hat == 'when_broadcast' then
    local message = literal_string(first)
    if message then return sanitize_identifier('when_broadcast_' .. message, 'when_broadcast') end
    return 'when_broadcast'
  end
  if hat == 'when_this_sprite_clicked' then return 'when_clicked' end
  if hat == 'when_stage_clicked' then return 'when_stage_clicked' end
  if hat == 'when_backdrop_switches_to' then
    local name = literal_string(first)
    if name then return sanitize_identifier('when_backdrop_' .. name, 'when_backdrop') end
    return 'when_backdrop'
  end
  if hat == 'when_greater_than' then return 'when_greater_than' end
  if hat == 'when_touching' then return 'when_touching' end
  if hat == 'when_cloned' then return 'when_cloned' end
  return sanitize_identifier(hat or 'script', 'script')
end

local function hat_event_prefix(script, ctx)
  local spec = HAT_EVENTS[script.hat]
  if not spec then return nil end
  local parts = { '{ when = "' .. spec.when .. '"' }
  for _, field in ipairs(spec.fields or {}) do
    local arg = script.args and script.args[field.index]
    if arg == nil then arg = { k = 'lit', value = '' } end
    parts[#parts + 1] = field.key .. ' = ' .. emit_expr(arg, ctx)
  end
  parts[#parts + 1] = 'run = '
  return table.concat(parts, ', ')
end

local HAT_GROUP = {
  when_green_flag = 'green_flag',
  when_key_pressed = 'keys',
  when_this_sprite_clicked = 'clicked',
  when_stage_clicked = 'stage_clicked',
  when_backdrop_switches_to = 'backdrop',
  when_greater_than = 'greater_than',
  when_touching = 'touching',
  when_cloned = 'cloned',
}

local function group_name(script)
  if script.hat == 'when_broadcast' then
    local name = script.args[1]
    local text = name and name.k == 'lit' and type(name.value) == 'string' and name.value or ''
    return sanitize_identifier('broadcast_' .. text, 'broadcast')
  end
  return HAT_GROUP[script.hat] or sanitize_identifier(script.hat, 'script')
end

local function group_scripts(scripts)
  local groups, order = {}, {}
  for _, script in ipairs(scripts) do
    local name = group_name(script)
    local group = groups[name]
    if not group then
      group = { name = name, scripts = {} }
      groups[name] = group
      order[#order + 1] = group
    end
    group.scripts[#group.scripts + 1] = script
  end
  return order
end

M.script_function_name = script_function_name
M.hat_event_prefix = hat_event_prefix
M.group_scripts = group_scripts

return M
