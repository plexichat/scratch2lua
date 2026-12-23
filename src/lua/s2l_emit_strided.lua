-- Strided repeat-loop lowering for Scratch variables with a constant
-- increment at the end of the body.

local S = require("s2l_state")
local util = require("s2l_util")
local pad = util.pad
local lua_value = util.lua_value
local js_number = util.js_number
local types = require("s2l_types")
local constant_number = types.constant_number
local emit_cache = require("s2l_emit_cache")
local var_text = emit_cache.var_text
local var_num_text = emit_cache.var_num_text

local M = {}

local YIELDING = {
  wait = true, wait_until = true, broadcast_and_wait = true, ask_and_wait = true,
  glide_to = true, glide_to_xy = true, say_for = true, think_for = true,
  play_sound_until_done = true,
}

local function canonical_numeric(value)
  if type(value) == 'number' then return value == value and value ~= math.huge and value ~= -math.huge end
  if type(value) == 'string' then
    local number = js_number(value)
    return number ~= nil and number == number and number ~= math.huge and number ~= -math.huge and
      tostring(number) == value
  end
  return false
end

local function previous_sets_canonical(prev, owner, name)
  if type(prev) ~= 'table' or prev.k ~= 'setvar' then return false end
  if prev.owner ~= owner or prev.name ~= name then return false end
  local value = prev.value
  if type(value) ~= 'table' or value.k ~= 'lit' then return false end
  return canonical_numeric(value.value)
end

local function stride_of(statement, owner, name)
  if statement.k == 'changevar' and statement.owner == owner and statement.name == name then
    local stride = constant_number(statement.value)
    if stride ~= nil and stride == stride and stride ~= 0 and stride ~= math.huge and stride ~= -math.huge then
      return stride
    end
  elseif statement.k == 'setvar' and statement.owner == owner and statement.name == name then
    local value = statement.value
    if type(value) == 'table' and value.k == 'bin' and value.op == '+' then
      local left, right = value.left, value.right
      if type(left) == 'table' and left.k == 'var' and left.owner == owner and left.name == name then
        local stride = constant_number(right)
        if stride ~= nil and stride == stride and stride ~= 0 and stride ~= math.huge and stride ~= -math.huge then
          return stride
        end
      end
    end
  end
  return nil
end

local function body_has_unsafe(node, owner, name)
  if type(node) ~= 'table' then return false end
  local k = node.k
  if k == 'callproc' or k == 'wait_until' then return true end
  if k == 'call' or k == 'method' or k == 'tcall' then
    if YIELDING[node.name] then return true end
  end
  if k == 'setvar' or k == 'changevar' then
    if node.owner == owner and node.name == name then return true end
  elseif k == 'assign' then
    local target = node.target
    if type(target) == 'table' and target.k == 'var' and target.owner == owner and target.name == name then
      return true
    end
  elseif k == 'foreach' then
    if node.owner == owner and node.name == name then return true end
  end
  for key, value in pairs(node) do
    if key ~= 'comments' and type(value) == 'table' then
      if body_has_unsafe(value, owner, name) then return true end
    end
  end
  return false
end

local function positive_integer_literal(expr)
  return type(expr) == 'table' and expr.k == 'lit' and type(expr.value) == 'number' and
    expr.value == expr.value and expr.value > 0 and expr.value == math.floor(expr.value)
end

local function local_name(ctx, base)
  ctx.used_names = ctx.used_names or {}
  if not ctx.used_names[base] then ctx.used_names[base] = true; return base end
  local index = 2
  while ctx.used_names[base .. index] do index = index + 1 end
  local name = base .. index
  ctx.used_names[name] = true
  return name
end

function M.emit(statement, depth, ctx, emit_body, repeat_limit)
  if not ctx.in_warp then return nil end
  local body = statement.body or {}
  if #body == 0 then return nil end
  local last = body[#body]
  local owner, name
  if last.k == 'changevar' then
    owner, name = last.owner, last.name
  elseif last.k == 'setvar' then
    owner, name = last.owner, last.name
  else
    return nil
  end
  local stride = stride_of(last, owner, name)
  if stride == nil then return nil end
  if not previous_sets_canonical(ctx.prev_stmt, owner, name) then return nil end
  if ctx.cached_vars and ctx.cached_vars[name] then return nil end
  if ctx.builders and ctx.builders[owner .. '\0' .. name] then return nil end
  local rest = {}
  for index = 1, #body - 1 do rest[index] = body[index] end
  for _, item in ipairs(rest) do
    if body_has_unsafe(item, owner, name) then return nil end
  end
  local p = pad(depth)
  local first_name = local_name(ctx, 'first')
  local count_name = local_name(ctx, 'count')
  local k_name = local_name(ctx, 'k')
  local i_name = local_name(ctx, 'i')
  local raw = var_text(ctx, owner, name)
  local num = var_num_text(ctx, owner, name)
  local limit = repeat_limit(statement.count, ctx)
  local positive = positive_integer_literal(statement.count)
  local count_expr = positive and limit or ('math.max(0, ' .. limit .. ')')
  local stride_text = lua_value(stride)
  local lines = {}
  lines[#lines + 1] = p .. 'local ' .. first_name .. ' = ' .. num
  lines[#lines + 1] = p .. 'local ' .. count_name .. ' = ' .. count_expr
  lines[#lines + 1] = p .. 'for ' .. k_name .. ' = 0, ' .. count_name .. ' - 1 do'
  lines[#lines + 1] = p .. '  local ' .. i_name .. ' = ' .. first_name .. ' + ' .. k_name .. ' * ' .. stride_text
  lines[#lines + 1] = p .. '  ' .. raw .. ' = ' .. i_name
  lines[#lines + 1] = p .. '  ' .. num .. ' = ' .. i_name
  local saved_overrides = ctx.var_num_overrides
  local overrides = {}
  if saved_overrides then for key, value in pairs(saved_overrides) do overrides[key] = value end end
  overrides[owner .. '\0' .. name] = i_name
  ctx.var_num_overrides = overrides
  local body_lines = emit_body(rest, depth + 1, ctx)
  ctx.var_num_overrides = saved_overrides
  for _, line in ipairs(body_lines) do lines[#lines + 1] = line end
  lines[#lines + 1] = p .. 'end'
  local final = first_name .. ' + ' .. count_name .. ' * ' .. stride_text
  if positive then
    lines[#lines + 1] = p .. raw .. ' = ' .. final
    lines[#lines + 1] = p .. num .. ' = ' .. final
  else
    lines[#lines + 1] = p .. 'if ' .. count_name .. ' > 0 then'
    lines[#lines + 1] = p .. '  ' .. raw .. ' = ' .. final
    lines[#lines + 1] = p .. '  ' .. num .. ' = ' .. final
    lines[#lines + 1] = p .. 'end'
  end
  return lines
end

return M
