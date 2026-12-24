-- String-splitter idiom recognition: a warp character scan that appends each
-- field to a list and always appends the trailing field is emitted as the
-- idiomatic string.find/string.sub splitter loop.  The rewrite preserves the
-- final values of the Scratch accumulator and loop variables, the list append
-- cap, and the exact single non-letter delimiter semantics.

local S = require("s2l_state")
local emit_util = S.emit_util
local util = require("s2l_util")
local pad = util.pad
local field_access = util.field_access
local ast = require("s2l_ast")
local emit_expr = require("s2l_emit_expr").emit_expr
local emit_cache = require("s2l_emit_cache")
local var_owner_text = emit_cache.var_owner_text

local M = {}

local function fresh_name(ctx, base)
  ctx.used_names = ctx.used_names or {}
  local used = ctx.used_names
  local name = base
  local suffix = 2
  while used[name] or (ctx.param_names and ctx.param_names[name]) or
      (ctx.builder_names and ctx.builder_names[name]) or
      (ctx.cse_names and ctx.cse_names[name]) do
    name = base .. '_' .. suffix
    suffix = suffix + 1
  end
  used[name] = true
  return name
end

local function is_empty_lit(expr)
  return type(expr) == 'table' and expr.k == 'lit' and expr.value == ''
end

local function is_var(expr, owner, name)
  return type(expr) == 'table' and expr.k == 'var' and
    expr.owner == owner and expr.name == name
end

local function is_list(expr, owner, name)
  return type(expr) == 'table' and expr.k == 'list' and
    expr.owner == owner and expr.name == name
end

local function is_single_nonletter(expr)
  if type(expr) ~= 'table' then return false end
  if expr.k == 'lit' then
    if type(expr.value) ~= 'string' or #expr.value ~= 1 then return false end
    local byte = string.byte(expr.value)
    return byte < 128 and not ((byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122))
  end
  if expr.k == 'param' then
    return expr.ref ~= nil and expr.ref.single_nonletter == true
  end
  return false
end

local function same_expr(a, b)
  if a == b then return true end
  if type(a) ~= 'table' or type(b) ~= 'table' then return false end
  if a.k ~= b.k then return false end
  local k = a.k
  if k == 'lit' or k == 'hex' then
    return type(a.value) == type(b.value) and a.value == b.value
  end
  if k == 'var' or k == 'list' or k == 'prop' or k == 'param' then
    return a.owner == b.owner and a.name == b.name
  end
  if k == 'bin' then
    return a.op == b.op and same_expr(a.left, b.left) and same_expr(a.right, b.right)
  end
  if k == 'un' or k == 'bool' or k == 'len' then
    return a.op == b.op and same_expr(a.value, b.value)
  end
  if k == 'call' or k == 'method' or k == 'tcall' then
    if a.name ~= b.name then return false end
    local aa, ba = a.args or {}, b.args or {}
    if #aa ~= #ba then return false end
    for i = 1, #aa do
      if not same_expr(aa[i], ba[i]) then return false end
    end
    return true
  end
  if k == 'index' then
    return same_expr(a.base, b.base) and same_expr(a.index, b.index)
  end
  if k == 'listr' then
    return same_expr(a.list, b.list) and same_expr(a.idx, b.idx) and a.floor == b.floor
  end
  if k == 'coalesce' then
    return same_expr(a.left, b.left) and same_expr(a.right, b.right)
  end
  if k == 'table' then
    local aa, ba = a.items or {}, b.items or {}
    if #aa ~= #ba then return false end
    for i = 1, #aa do
      if not same_expr(aa[i], ba[i]) then return false end
    end
    return true
  end
  return false
end

local function expr_references(expr, forbidden_vars, forbidden_lists)
  if type(expr) ~= 'table' then return false end
  local k = expr.k
  if k == 'var' then
    return forbidden_vars[expr.owner .. '\0' .. expr.name] == true
  end
  if k == 'list' then
    return forbidden_lists[expr.owner .. '\0' .. expr.name] == true
  end
  if k == 'listr' then
    if expr_references(expr.list, forbidden_vars, forbidden_lists) then return true end
    return expr_references(expr.idx, forbidden_vars, forbidden_lists)
  end
  if k == 'call' or k == 'method' or k == 'tcall' then
    for _, arg in ipairs(expr.args or {}) do
      if expr_references(arg, forbidden_vars, forbidden_lists) then return true end
    end
    return false
  end
  if k == 'bin' or k == 'coalesce' then
    return expr_references(expr.left, forbidden_vars, forbidden_lists) or
      expr_references(expr.right, forbidden_vars, forbidden_lists)
  end
  if k == 'un' or k == 'bool' or k == 'len' then
    return expr_references(expr.value, forbidden_vars, forbidden_lists)
  end
  if k == 'index' then
    return expr_references(expr.base, forbidden_vars, forbidden_lists) or
      expr_references(expr.index, forbidden_vars, forbidden_lists)
  end
  if k == 'table' then
    for _, item in ipairs(expr.items or {}) do
      if expr_references(item, forbidden_vars, forbidden_lists) then return true end
    end
  end
  return false
end

local function match_splitter(body, index, ctx)
  if not ctx.in_warp then return nil end
  local s1 = body[index]
  local s2 = body[index + 1]
  local s3 = body[index + 2]
  if type(s1) ~= 'table' or s1.k ~= 'setvar' or not is_empty_lit(s1.value) then return nil end
  if type(s2) ~= 'table' or s2.k ~= 'foreach' or s2.list_expr ~= nil then return nil end
  if type(s3) ~= 'table' or s3.k ~= 'tcall' or s3.name ~= 'insert' then return nil end
  local acc_owner, acc_name = s1.owner, s1.name
  local loop_owner, loop_name = s2.owner, s2.name
  if acc_owner == nil or acc_name == nil or loop_owner == nil or loop_name == nil then return nil end
  if acc_owner == loop_owner and acc_name == loop_name then return nil end
  local count = s2.count_expr
  if type(count) ~= 'table' or count.k ~= 'call' or count.name ~= 'length' or
      #(count.args or {}) ~= 1 then return nil end
  local str_expr = count.args[1]
  if type(str_expr) ~= 'table' then return nil end
  if not emit_util.expr_repeatable(str_expr) or not emit_util.expr_without_random(str_expr) then
    return nil
  end
  local loop_body = s2.body or {}
  if #loop_body ~= 1 then return nil end
  local if_stmt = loop_body[1]
  if type(if_stmt) ~= 'table' or if_stmt.k ~= 'if' then return nil end
  local cond = if_stmt.cond
  if type(cond) ~= 'table' or cond.k ~= 'call' or cond.name ~= 'eq' or
      #(cond.args or {}) ~= 2 then return nil end
  local function letter_of_matches(expr)
    if type(expr) ~= 'table' or expr.k ~= 'call' or expr.name ~= 'letter_of' or
        #(expr.args or {}) ~= 2 then return false end
    return is_var(expr.args[1], loop_owner, loop_name) and
      same_expr(expr.args[2], str_expr)
  end
  local delim_expr
  if letter_of_matches(cond.args[1]) then
    delim_expr = cond.args[2]
  elseif letter_of_matches(cond.args[2]) then
    delim_expr = cond.args[1]
  else
    return nil
  end
  if not is_single_nonletter(delim_expr) then return nil end
  if not emit_util.expr_repeatable(delim_expr) or not emit_util.expr_without_random(delim_expr) then
    return nil
  end
  local then_body = if_stmt.body or {}
  local else_body = if_stmt.orelse or {}
  if #then_body ~= 2 or #else_body ~= 1 then return nil end
  local append_stmt = then_body[1]
  local reset_stmt = then_body[2]
  local else_stmt = else_body[1]
  if type(append_stmt) ~= 'table' or append_stmt.k ~= 'tcall' or
      append_stmt.name ~= 'insert' or #(append_stmt.args or {}) ~= 2 then return nil end
  local out_list = append_stmt.args[1]
  if type(out_list) ~= 'table' or out_list.k ~= 'list' then return nil end
  if not is_var(append_stmt.args[2], acc_owner, acc_name) then return nil end
  if type(reset_stmt) ~= 'table' or reset_stmt.k ~= 'setvar' or
      reset_stmt.owner ~= acc_owner or reset_stmt.name ~= acc_name or
      not is_empty_lit(reset_stmt.value) then return nil end
  if type(else_stmt) ~= 'table' or else_stmt.k ~= 'setvar' or
      else_stmt.owner ~= acc_owner or else_stmt.name ~= acc_name then return nil end
  local join = else_stmt.value
  if type(join) ~= 'table' or join.k ~= 'bin' or join.op ~= '..' then return nil end
  if not is_var(join.left, acc_owner, acc_name) then return nil end
  if not letter_of_matches(join.right) then return nil end
  if type(s3.args) ~= 'table' or #s3.args ~= 2 then return nil end
  if not is_list(s3.args[1], out_list.owner, out_list.name) then return nil end
  if not is_var(s3.args[2], acc_owner, acc_name) then return nil end
  if ctx.builders and (ctx.builders[acc_owner .. '\0' .. acc_name] or
      ctx.builders[loop_owner .. '\0' .. loop_name]) then return nil end
  if ctx.cached_vars and ((acc_owner == 'local' and ctx.cached_vars[acc_name]) or
      (loop_owner == 'local' and ctx.cached_vars[loop_name])) then return nil end
  local forbidden_vars = {
    [acc_owner .. '\0' .. acc_name] = true,
    [loop_owner .. '\0' .. loop_name] = true,
  }
  local forbidden_lists = { [out_list.owner .. '\0' .. out_list.name] = true }
  if expr_references(str_expr, forbidden_vars, forbidden_lists) then return nil end
  return {
    acc_owner = acc_owner, acc_name = acc_name,
    loop_owner = loop_owner, loop_name = loop_name,
    str_expr = str_expr, delim_expr = delim_expr, out_list = out_list,
    statements = { s1, s2, if_stmt, append_stmt, reset_stmt, else_stmt, s3 },
  }
end

local function emit_splitter(pattern, depth, ctx)
  local p = pad(depth)
  local lines = {}
  for _, statement in ipairs(pattern.statements) do
    for _, line in ipairs(emit_util.node_comment_lines(statement, depth)) do
      lines[#lines + 1] = line
    end
  end
  local str_expr = pattern.str_expr
  local delim_expr = pattern.delim_expr
  local str_text
  local line_text_name = nil
  if emit_util.expr_is_string(str_expr, ctx) then
    str_text = emit_expr(str_expr, ctx)
  else
    line_text_name = fresh_name(ctx, 'line_text')
    str_text = line_text_name
    lines[#lines + 1] = p .. 'local ' .. line_text_name .. ' = to_string(' ..
      emit_expr(str_expr, ctx) .. ')'
  end
  local start_name = fresh_name(ctx, 'start')
  local p_name = fresh_name(ctx, 'p')
  local list_text = emit_expr(pattern.out_list, ctx)
  local delim_text = emit_expr(delim_expr, ctx)
  local delim_len_text = emit_expr(ast.len(delim_expr), ctx)
  local len_text = line_text_name and ('#' .. line_text_name) or
    emit_expr(ast.len(str_expr), ctx)
  local acc_target = field_access(var_owner_text(ctx, pattern.acc_owner) .. '.vars',
    pattern.acc_name)
  local loop_target = field_access(var_owner_text(ctx, pattern.loop_owner) .. '.vars',
    pattern.loop_name)
  lines[#lines + 1] = p .. 'local ' .. start_name .. ' = 1'
  lines[#lines + 1] = p .. 'while true do'
  lines[#lines + 1] = p .. '  local ' .. p_name .. ' = string.find(' .. str_text ..
    ', ' .. delim_text .. ', ' .. start_name .. ', true)'
  lines[#lines + 1] = p .. '  if not ' .. p_name .. ' then break end'
  lines[#lines + 1] = p .. '  if #' .. list_text .. ' < 200000 then ' .. list_text ..
    '[#' .. list_text .. ' + 1] = string.sub(' .. str_text .. ', ' .. start_name ..
    ', ' .. p_name .. ' - 1) end'
  lines[#lines + 1] = p .. '  ' .. start_name .. ' = ' .. p_name .. ' + ' .. delim_len_text
  lines[#lines + 1] = p .. 'end'
  lines[#lines + 1] = p .. 'if #' .. list_text .. ' < 200000 then ' .. list_text ..
    '[#' .. list_text .. ' + 1] = string.sub(' .. str_text .. ', ' .. start_name .. ') end'
  lines[#lines + 1] = p .. acc_target .. ' = string.sub(' .. str_text .. ', ' .. start_name .. ')'
  lines[#lines + 1] = p .. 'if ' .. len_text .. ' >= 1 then ' .. loop_target .. ' = ' ..
    len_text .. ' end'
  return lines
end

function M.emit_body(body, depth, ctx, in_warp, emit_stmt, cse_prepare)
  if in_warp ~= nil then ctx.in_warp = in_warp end
  local lines = {}
  local line_count = 0
  body = body or {}
  local index = 1
  local count = #body
  while index <= count do
    local statement = body[index]
    local pattern
    if ctx.in_warp and statement.k == 'setvar' then
      local value = statement.value
      if type(value) == 'table' and value.k == 'lit' and value.value == '' then
        pattern = match_splitter(body, index, ctx)
      end
    end
    if pattern then
      local saved_prev = ctx.prev_stmt
      local saved_range = ctx.range
      ctx.prev_stmt = index > 1 and body[index - 1] or nil
      ctx.stmt_has_following = index + 3 <= count
      ctx.range = statement._range
      for offset = 0, 2 do
        local part = body[index + offset]
        if part and part._spill_before_keys then
          for _, line in ipairs(emit_util.cache_spill_lines(ctx, depth, part._spill_before_keys)) do
            line_count = line_count + 1
            lines[line_count] = line
          end
        end
      end
      for _, line in ipairs(emit_splitter(pattern, depth, ctx)) do
        line_count = line_count + 1
        lines[line_count] = line
      end
      for offset = 0, 2 do
        local part = body[index + offset]
        if part and part._spill_keys then
          for _, line in ipairs(emit_util.cache_spill_lines(ctx, depth, part._spill_keys)) do
            line_count = line_count + 1
            lines[line_count] = line
          end
        end
      end
      ctx.prev_stmt = saved_prev
      ctx.range = saved_range
      index = index + 3
    else
      local saved_prev = ctx.prev_stmt
      ctx.prev_stmt = index > 1 and body[index - 1] or nil
      ctx.stmt_has_following = index < count
      ctx.range = statement._range
      if statement.comments then
        for _, line in ipairs(emit_util.node_comment_lines(statement, depth)) do
          line_count = line_count + 1
          lines[line_count] = line
        end
      end
      local cse_lines, saved_cse = cse_prepare(statement, depth, ctx)
      for i = 1, #cse_lines do
        line_count = line_count + 1
        lines[line_count] = cse_lines[i]
      end
      if statement._spill_before_keys then
        local spill = emit_util.cache_spill_lines(ctx, depth, statement._spill_before_keys)
        for i = 1, #spill do
          line_count = line_count + 1
          lines[line_count] = spill[i]
        end
      end
      local stmt_lines = emit_stmt(statement, depth, ctx)
      for i = 1, #stmt_lines do
        line_count = line_count + 1
        lines[line_count] = stmt_lines[i]
      end
      if statement._spill_keys then
        local spill = emit_util.cache_spill_lines(ctx, depth, statement._spill_keys)
        for i = 1, #spill do
          line_count = line_count + 1
          lines[line_count] = spill[i]
        end
      end
      ctx.cse = saved_cse
      ctx.prev_stmt = saved_prev
      if ctx.opt >= 2 and statement.k == 'call' and
          (statement.name == 'stop_this_script' or statement.name == 'stop_all') then
        break
      end
      index = index + 1
    end
  end
  return lines
end

return M
