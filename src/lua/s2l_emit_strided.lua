-- Counted-loop lowering for repeat loops that walk a list with a manual
-- strided index: local i = first; for _ = 1, count do ... i = i + stride end
-- becomes local count = limit; for k = 0, count - 1 do local i = first + k * stride ... end.

local S = require("s2l_state")
local CLASS = S.CLASS
local emit_util = S.emit_util
local util = require("s2l_util")
local pad = util.pad
local field_access = util.field_access
local emit_expr_mod = require("s2l_emit_expr")
local emit_expr = emit_expr_mod.emit_expr
local num_operand_text = emit_expr_mod.num_operand_text
local emit_cache = require("s2l_emit_cache")
local var_text = emit_cache.var_text
local var_num_text = emit_cache.var_num_text
local var_owner_text = emit_cache.var_owner_text
local infer = require("s2l_infer").infer
local fold = require("s2l_fold")
local fold_expr = fold.fold_expr
local unique_identifier = util.unique_identifier
local sanitize_identifier = util.sanitize_identifier

local M = {}

local function repeat_limit(expr, ctx)
  if ctx.opt >= 1 then expr = fold_expr(expr) end
  if type(expr) == 'table' and expr.k == 'lit' and type(expr.value) ~= 'boolean' then
    if type(expr.value) == 'number' then
      if expr.value == math.floor(expr.value) then return tostring(math.floor(expr.value)) end
      return tostring(util.scratch_round(expr.value))
    end
  end
  if emit_util.expr_is_integer(expr) then
    return emit_expr(expr, ctx)
  end
  return 'math.floor(' .. num_operand_text(expr, ctx, 0) .. ' + 0.5)'
end

local function matches_var(expr, owner, name)
  return type(expr) == 'table' and expr.k == 'var' and
    expr.owner == owner and expr.name == name
end

local function counter_of_last(last)
  if last.k == 'changevar' then
    return last.owner, last.name, last.value
  end
  if last.k == 'setvar' and type(last.value) == 'table' and
      last.value.k == 'bin' and last.value.op == '+' then
    local value = last.value
    if matches_var(value.left, last.owner, last.name) then
      return last.owner, last.name, value.right
    end
    if matches_var(value.right, last.owner, last.name) then
      return last.owner, last.name, value.left
    end
  end
  return nil
end

local function constant_stride(expr)
  local folded = fold_expr(expr)
  if type(folded) ~= 'table' or folded.k ~= 'lit' then return nil end
  local value = folded.value
  if type(value) ~= 'number' then return nil end
  if value ~= value or value == math.huge or value == -math.huge then return nil end
  if value == 0 or value ~= math.floor(value) then return nil end
  return value
end

local body_writes

local function stmt_writes(stmt, owner, name)
  local k = stmt.k
  if (k == 'setvar' or k == 'changevar') and stmt.owner == owner and stmt.name == name then
    return true
  end
  if k == 'foreach' and stmt.owner == owner and stmt.name == name then return true end
  if k == 'assign' and matches_var(stmt.target, owner, name) then return true end
  if k == 'if' then
    return body_writes(stmt.body, owner, name) or body_writes(stmt.orelse, owner, name)
  end
  if k == 'repeat' or k == 'forever' or k == 'repeat_until' or
      k == 'while' or k == 'foreach' then
    return body_writes(stmt.body, owner, name)
  end
  return false
end

body_writes = function(body, owner, name)
  for _, stmt in ipairs(body or {}) do
    if stmt_writes(stmt, owner, name) then return true end
  end
  return false
end

local function body_unsafe(body)
  for _, stmt in ipairs(body or {}) do
    local k = stmt.k
    if k == 'call' then
      if emit_util.cache_call_mode(stmt.name) ~= 'none' then return true end
    elseif k == 'method' then
      if emit_util.cache_method_mode(stmt.name) ~= 'none' then return true end
    elseif k == 'callproc' or k == 'wait_until' then
      return true
    elseif k == 'if' then
      if body_unsafe(stmt.body) or body_unsafe(stmt.orelse) then return true end
    elseif k == 'repeat' or k == 'forever' or k == 'repeat_until' or
        k == 'while' or k == 'foreach' then
      if body_unsafe(stmt.body) then return true end
    end
  end
  return false
end

local function numeric_expr(expr, ctx)
  return infer.expr_is_numeric_value(expr, ctx.numeric_locals or {},
    ctx.numeric_globals or {}, CLASS.active_strict, CLASS.global_strict, false,
    CLASS.active_number, CLASS.global_number)
end

local function plan(statement, ctx)
  local body = statement.body or {}
  if #body == 0 then return nil end
  local last = body[#body]
  local owner, name, stride_expr = counter_of_last(last)
  if not owner then return nil end
  local stride = constant_stride(stride_expr)
  if not stride then return nil end
  for index = 1, #body - 1 do
    if stmt_writes(body[index], owner, name) then return nil end
  end
  if body_unsafe(body) then return nil end
  local prev = ctx.prev_stmt
  if not prev or (prev.k ~= 'setvar' and prev.k ~= 'changevar') then return nil end
  if prev.owner ~= owner or prev.name ~= name then return nil end
  if not numeric_expr(prev.value, ctx) then return nil end
  return { owner = owner, name = name, stride = stride }
end

function M.emit(statement, depth, ctx, SB, emit_body)
  local p = pad(depth)
  local info = plan(statement, ctx)
  if not info then return nil end
  local owner, name, stride = info.owner, info.name, info.stride
  var_text(ctx, owner, name)
  local base_num = var_num_text(ctx, owner, name)
  local count_expr = repeat_limit(statement.count, ctx)

  ctx.used_names = ctx.used_names or {}
  local count_name = unique_identifier('count', ctx.used_names)
  ctx.used_names[count_name] = true
  local k_name = unique_identifier('k', ctx.used_names)
  ctx.used_names[k_name] = true
  local ind_name = unique_identifier(sanitize_identifier(name, 'i'), ctx.used_names)
  ctx.used_names[ind_name] = true

  local step
  if stride == 1 then
    step = base_num .. ' + ' .. k_name
  elseif stride == -1 then
    step = base_num .. ' - ' .. k_name
  else
    step = base_num .. ' + ' .. k_name .. ' * ' .. tostring(stride)
  end

  local trimmed = {}
  for key, value in pairs(statement) do trimmed[key] = value end
  local trimmed_body = {}
  for index = 1, #statement.body - 1 do trimmed_body[index] = statement.body[index] end
  trimmed.body = trimmed_body

  local ind_entry = {
    raw_local = ind_name, num_local = ind_name,
    used_raw = false, used_num = false, written = false,
  }
  local saved_induction = ctx.induction
  local induction = {}
  if saved_induction then
    for key, value in pairs(saved_induction) do induction[key] = value end
  end
  induction[owner .. '\0' .. name] = ind_entry
  ctx.induction = induction

  local header = {
    p .. 'for ' .. k_name .. ' = 0, ' .. count_name .. ' - 1 do',
    pad(depth + 1) .. 'local ' .. ind_name .. ' = ' .. step,
  }
  local loop_lines = SB.emit_loop(trimmed, depth, ctx, header, p .. 'end')
  ctx.induction = saved_induction

  local lines = {}
  lines[#lines + 1] = p .. 'local ' .. count_name .. ' = ' .. count_expr
  for _, line in ipairs(loop_lines) do lines[#lines + 1] = line end

  local update
  if stride == 1 then
    update = base_num .. ' + ' .. count_name
  elseif stride == -1 then
    update = base_num .. ' - ' .. count_name
  else
    update = base_num .. ' + ' .. count_name .. ' * ' .. tostring(stride)
  end
  local cached = owner == 'local' and ctx.cached_vars and ctx.cached_vars[name]
  local inner = pad(depth + 1)
  lines[#lines + 1] = p .. 'if ' .. count_name .. ' > 0 then'
  if cached then
    lines[#lines + 1] = inner .. cached.raw_local .. ' = ' .. update
    if cached.num_local ~= cached.raw_local then
      lines[#lines + 1] = inner .. cached.num_local .. ' = ' .. cached.raw_local
    end
  else
    local base = var_owner_text(ctx, owner)
    local vars_target = field_access(base .. '.vars', name)
    if owner == 'local' and CLASS.active_number[name] then
      local num_target = field_access(base .. '.n', name)
      lines[#lines + 1] = inner .. num_target .. ' = ' .. update
      lines[#lines + 1] = inner .. vars_target .. ' = ' .. num_target
    else
      lines[#lines + 1] = inner .. vars_target .. ' = ' .. update
    end
  end
  lines[#lines + 1] = p .. 'end'
  return lines
end

return M
