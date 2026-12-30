-- Loop-local promotion: Scratch variables accessed only inside a warp loop
-- whose body cannot yield or observe variables dynamically become Lua locals
-- for the loop, with write-back after the loop.

local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local S = require("s2l_state")
local CLASS = S.CLASS
local emit_util = S.emit_util
local list_is_number = S.list_is_number
local util = require("s2l_util")
local pad = util.pad
local field_access = util.field_access
local sanitize_identifier = util.sanitize_identifier
local unique_identifier = util.unique_identifier
local js_number = util.js_number
local lua_value = util.lua_value
local types = require("s2l_types")
local ast = require("s2l_ast")
local bin = ast.bin
local var = ast.var
local cmp_class = types.cmp_class
local numeric_method_arg = util.numeric_method_arg
local infer = require("s2l_infer").infer
local emit_cache = require("s2l_emit_cache")
local var_owner_text = emit_cache.var_owner_text

local M = {}

local function key_of(owner, name)
  return owner .. '\0' .. name
end

local function var_owner_ok(owner)
  return owner == 'local' or owner == 'global'
end

-- Calls that can yield, stop the thread, start/observe other threads or
-- clones, read variables dynamically, or are unknown blocks.  A loop that
-- contains any of them cannot promote a variable.
local UNSAFE_CALLS = {
  wait = true, wait_until = true, broadcast_and_wait = true, ask_and_wait = true,
  glide_to = true, glide_to_xy = true, say_for = true, think_for = true,
  play_sound_until_done = true,
  stop_this_script = true, stop_all = true,
  broadcast = true, create_clone = true, create_clone_of = true, delete_clone = true,
  of = true, get_var = true, set_var = true, get = true, change = true,
  show_variable = true, hide_variable = true, show_list = true, hide_list = true,
  unknown_procedure = true,
}

local function is_unsafe_name(name)
  return UNSAFE_CALLS[name] == true
end

local function numeric_call_arg(name, index)
  if name == 'wait' or name == 'letter_of' or name == 'to_number' then
    return index == 1
  end
  if name == 'list_insert' or name == 'list_set' or name == 'list_replace' or
      name == 'list_remove' then
    return index == 2
  end
  return false
end

-- Walk an expression, recording variable reads and whether each read is in a
-- numeric context (so a written variable knows whether it needs a numeric
-- shadow local).  `numeric_form` is true when the expression is emitted with
-- form 'num'; only a bare variable or an arithmetic expression propagates it.
local function walk_expr(expr, ctx, state, hot, numeric_form)
  if type(expr) ~= 'table' then return end
  local k = expr.k
  if k == 'var' then
    if var_owner_ok(expr.owner) then
      local key = key_of(expr.owner, expr.name)
      local entry = state.access[key]
      if not entry then
        entry = { owner = expr.owner, name = expr.name, key = key }
        state.access[key] = entry
        state.order[#state.order + 1] = entry
      end
      entry.read = true
      if hot then entry.hot = true end
      if numeric_form then
        entry.numeric = true
        state.numeric[key] = true
      end
    end
    return
  end
  if k == 'bin' then
    local op = expr.op
    if op == '+' or op == '-' or op == '*' or op == '/' or op == '%' then
      walk_expr(expr.left, ctx, state, hot, true)
      walk_expr(expr.right, ctx, state, hot, true)
    elseif op == '==' or op == '~=' or op == '<' or op == '>' or op == '<=' or op == '>=' then
      local lc = cmp_class(expr.left, ctx)
      local rc = cmp_class(expr.right, ctx)
      local numeric = lc == 'num' and rc == 'num'
      walk_expr(expr.left, ctx, state, hot, numeric)
      walk_expr(expr.right, ctx, state, hot, numeric)
    else
      walk_expr(expr.left, ctx, state, hot, false)
      walk_expr(expr.right, ctx, state, hot, false)
    end
    return
  end
  if k == 'un' or k == 'bool' or k == 'len' then
    walk_expr(expr.value, ctx, state, hot, false)
    return
  end
  if k == 'coalesce' then
    walk_expr(expr.left, ctx, state, hot, false)
    walk_expr(expr.right, ctx, state, hot, false)
    return
  end
  if k == 'index' then
    walk_expr(expr.base, ctx, state, hot, false)
    walk_expr(expr.index, ctx, state, hot, false)
    return
  end
  if k == 'listr' then
    walk_expr(expr.idx, ctx, state, hot, true)
    return
  end
  if k == 'table' then
    for _, item in ipairs(expr.items or {}) do
      walk_expr(item, ctx, state, hot, false)
    end
    return
  end
  if k == 'call' then
    local name = expr.name
    if is_unsafe_name(name) then state.unsafe = true end
    local args = expr.args or {}
    if name == 'eq' or name == 'not_eq' or name == 'lt' or name == 'gt' or
        name == 'le' or name == 'ge' then
      local lc = cmp_class(args[1], ctx)
      local rc = cmp_class(args[2], ctx)
      local numeric = lc == 'num' and rc == 'num'
      for _, arg in ipairs(args) do
        walk_expr(arg, ctx, state, hot, numeric)
      end
    elseif name == 'round' then
      for _, arg in ipairs(args) do walk_expr(arg, ctx, state, hot, true) end
    elseif name == 'mathop' then
      if args[1] then walk_expr(args[1], ctx, state, hot, false) end
      if args[2] then walk_expr(args[2], ctx, state, hot, true) end
    elseif name == 'list_item' then
      if args[1] then walk_expr(args[1], ctx, state, hot, false) end
      if args[2] then walk_expr(args[2], ctx, state, hot, true) end
    else
      for index, arg in ipairs(args) do
        walk_expr(arg, ctx, state, hot, numeric_call_arg(name, index))
      end
    end
    return
  end
  if k == 'method' then
    if is_unsafe_name(expr.name) then state.unsafe = true end
    for index, arg in ipairs(expr.args or {}) do
      walk_expr(arg, ctx, state, hot, numeric_method_arg(expr.name, index))
    end
    return
  end
  if k == 'tcall' then
    if is_unsafe_name(expr.name) then state.unsafe = true end
    for _, arg in ipairs(expr.args or {}) do
      walk_expr(arg, ctx, state, hot, false)
    end
    return
  end
end

local function mark_write(state, owner, name, hot)
  if not var_owner_ok(owner) then return end
  local key = key_of(owner, name)
  local entry = state.access[key]
  if not entry then
    entry = { owner = owner, name = name, key = key }
    state.access[key] = entry
    state.order[#state.order + 1] = entry
  end
  entry.write = true
  if hot then entry.hot = true end
  state.writes[key] = true
end

local function walk_stmt(stmt, ctx, state, hot)
  if type(stmt) ~= 'table' then return end
  local k = stmt.k
  if k == 'setvar' then
    mark_write(state, stmt.owner, stmt.name, hot)
    walk_expr(stmt.value, ctx, state, hot, false)
    local value = stmt.value
    local key = key_of(stmt.owner, stmt.name)
    if CLASS.may_be_nan(value) then state.may_be_nan[key] = true end
    local numeric_literal = type(value) == 'table' and value.k == 'lit' and
      type(value.value) == 'string' and js_number(value.value) ~= nil
    if not numeric_literal and not infer.expr_is_number_value(value,
        ctx.numeric_locals or {}, ctx.numeric_globals or {},
        CLASS.active_strict, CLASS.global_strict, CLASS.active_number, CLASS.global_number) then
      state.non_number_write[key] = true
    end
  elseif k == 'changevar' then
    mark_write(state, stmt.owner, stmt.name, hot)
    local key = key_of(stmt.owner, stmt.name)
    if CLASS.may_be_nan(bin('+', var(stmt.owner, stmt.name), stmt.value)) then
      state.may_be_nan[key] = true
    end
    if state.access[key] then
      state.access[key].read = true
      state.access[key].numeric = true
      state.numeric[key] = true
    end
    walk_expr(stmt.value, ctx, state, hot, true)
  elseif k == 'if' then
    walk_expr(stmt.cond, ctx, state, hot, false)
    for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner, ctx, state, hot) end
    for _, inner in ipairs(stmt.orelse or {}) do walk_stmt(inner, ctx, state, hot) end
  elseif k == 'repeat' then
    walk_expr(stmt.count, ctx, state, hot, true)
    for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner, ctx, state, hot) end
  elseif k == 'forever' then
    for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner, ctx, state, hot) end
  elseif k == 'repeat_until' or k == 'while' then
    walk_expr(stmt.cond, ctx, state, hot, false)
    for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner, ctx, state, hot) end
  elseif k == 'wait_until' then
    state.unsafe = true
    walk_expr(stmt.cond, ctx, state, hot, false)
  elseif k == 'foreach' then
    mark_write(state, stmt.owner, stmt.name, hot)
    walk_expr(stmt.list_expr, ctx, state, hot, false)
    walk_expr(stmt.count_expr, ctx, state, hot, true)
    if stmt.list_expr then
      local list = stmt.list_expr
      local key = key_of(stmt.owner, stmt.name)
      if not (type(list) == 'table' and list.k == 'list' and
          list_is_number(list.owner, list.name)) then
        state.non_number_write[key] = true
      elseif not emit_util.list_is_finite(list.owner, list.name) then
        state.may_be_nan[key] = true
      end
    end
    for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner, ctx, state, hot) end
  elseif k == 'callproc' then
    local callee = ctx.procedures_by_key and ctx.procedures_by_key[stmt.key]
    if callee == nil or callee.promotion_unsafe or callee.touches_all then
      state.unsafe = true
    else
      for var_key in pairs(callee.touched_vars or {}) do
        state.callee_touched[var_key] = true
      end
      for index, arg in ipairs(stmt.args or {}) do
        local param = callee.params and callee.params[index]
        local numeric = param ~= nil and param.numeric == true and not param.raw_used
        walk_expr(arg, ctx, state, hot, numeric)
      end
    end
  elseif k == 'call' or k == 'method' then
    if is_unsafe_name(stmt.name) then state.unsafe = true end
    for index, arg in ipairs(stmt.args or {}) do
      local numeric
      if k == 'method' then
        numeric = numeric_method_arg(stmt.name, index)
      else
        numeric = (stmt.name == 'list_set' or stmt.name == 'list_remove') and index == 2
      end
      walk_expr(arg, ctx, state, hot, numeric)
    end
  elseif k == 'tcall' then
    if is_unsafe_name(stmt.name) then state.unsafe = true end
    for _, arg in ipairs(stmt.args or {}) do
      walk_expr(arg, ctx, state, hot, false)
    end
  elseif k == 'assign' then
    if type(stmt.target) == 'table' and stmt.target.k == 'var' then
      mark_write(state, stmt.target.owner, stmt.target.name, hot)
      state.unsafe = true
    end
    walk_expr(stmt.target, ctx, state, hot, false)
    walk_expr(stmt.value, ctx, state, hot, false)
  elseif k == 'compact' then
    state.unsafe = true
    walk_expr(stmt.cond, ctx, state, hot, false)
    for _, field in ipairs({ 'write_var', 'read_var', 'item_var', 'i_var' }) do
      local v = stmt[field]
      if type(v) == 'table' and var_owner_ok(v.owner) then
        local key = key_of(v.owner, v.name)
        state.access[key] = state.access[key] or
          { owner = v.owner, name = v.name, key = key }
        state.access[key].write = true
        state.access[key].hot = true
      end
    end
  elseif k == 'unsupported' then
    state.unsafe = true
  end
end

local function scan_loop(statement, ctx, state)
  local kind = statement.k
  if kind == 'repeat' then
    walk_expr(statement.count, ctx, state, false, true)
  elseif kind == 'repeat_until' or kind == 'while' then
    walk_expr(statement.cond, ctx, state, true, false)
  elseif kind == 'foreach' then
    mark_write(state, statement.owner, statement.name, true)
    walk_expr(statement.list_expr, ctx, state, false, false)
    walk_expr(statement.count_expr, ctx, state, false, true)
  end
  for _, stmt in ipairs(statement.body or {}) do
    walk_stmt(stmt, ctx, state, true)
  end
end

-- Variables accessed anywhere in the enclosing procedure/script body outside
-- the loop subtree cannot be promoted: the loop local would go stale.
local function scan_outside(node, loop, ctx, outside)
  if type(node) ~= 'table' or node == loop then return end
  local k = node.k
  if k == 'var' then
    local owner = node.owner
    if owner == 'local' or owner == 'global' then
      outside[owner .. '\0' .. node.name] = true
    end
    return
  end
  if k == 'setvar' or k == 'changevar' then
    local owner = node.owner
    if owner == 'local' or owner == 'global' then
      outside[owner .. '\0' .. node.name] = true
    end
    scan_outside(node.value, loop, ctx, outside)
    return
  end
  if k == 'foreach' then
    local owner = node.owner
    if owner == 'local' or owner == 'global' then
      outside[owner .. '\0' .. node.name] = true
    end
    scan_outside(node.list_expr, loop, ctx, outside)
    scan_outside(node.count_expr, loop, ctx, outside)
    for _, inner in ipairs(node.body or {}) do scan_outside(inner, loop, ctx, outside) end
    return
  end
  if k == 'compact' then
    for _, field in ipairs({ 'write_var', 'read_var', 'item_var', 'i_var' }) do
      local v = node[field]
      if type(v) == 'table' then
        local owner = v.owner
        if owner == 'local' or owner == 'global' then
          outside[owner .. '\0' .. v.name] = true
        end
      end
    end
    scan_outside(node.cond, loop, ctx, outside)
    return
  end
  if k == 'assign' then
    local target = node.target
    if type(target) == 'table' and target.k == 'var' then
      local owner = target.owner
      if owner == 'local' or owner == 'global' then
        outside[owner .. '\0' .. target.name] = true
      end
    end
    scan_outside(node.target, loop, ctx, outside)
    scan_outside(node.value, loop, ctx, outside)
    return
  end
  if k == 'if' then
    scan_outside(node.cond, loop, ctx, outside)
    for _, inner in ipairs(node.body or {}) do scan_outside(inner, loop, ctx, outside) end
    for _, inner in ipairs(node.orelse or {}) do scan_outside(inner, loop, ctx, outside) end
    return
  end
  if k == 'repeat' then
    scan_outside(node.count, loop, ctx, outside)
    for _, inner in ipairs(node.body or {}) do scan_outside(inner, loop, ctx, outside) end
    return
  end
  if k == 'forever' then
    for _, inner in ipairs(node.body or {}) do scan_outside(inner, loop, ctx, outside) end
    return
  end
  if k == 'repeat_until' or k == 'while' then
    scan_outside(node.cond, loop, ctx, outside)
    for _, inner in ipairs(node.body or {}) do scan_outside(inner, loop, ctx, outside) end
    return
  end
  if k == 'wait_until' then
    scan_outside(node.cond, loop, ctx, outside)
    return
  end
  if k == 'call' or k == 'method' or k == 'tcall' or k == 'callproc' then
    for _, arg in ipairs(node.args or {}) do scan_outside(arg, loop, ctx, outside) end
    return
  end
  if k == 'bin' or k == 'coalesce' then
    scan_outside(node.left, loop, ctx, outside)
    scan_outside(node.right, loop, ctx, outside)
    return
  end
  if k == 'un' or k == 'bool' or k == 'len' then
    scan_outside(node.value, loop, ctx, outside)
    return
  end
  if k == 'index' then
    scan_outside(node.base, loop, ctx, outside)
    scan_outside(node.index, loop, ctx, outside)
    return
  end
  if k == 'listr' then
    scan_outside(node.idx, loop, ctx, outside)
    return
  end
  if k == 'table' then
    for _, item in ipairs(node.items or {}) do scan_outside(item, loop, ctx, outside) end
    return
  end
end

local function excluded_key(ctx, owner, name, added_builders)
  local key = key_of(owner, name)
  if ctx.promoted and ctx.promoted[key] then return true end
  if ctx.induction and ctx.induction[key] then return true end
  if owner == 'local' and ctx.cached_vars and ctx.cached_vars[name] then return true end
  if owner == 'global' and ctx.cached_globals and ctx.cached_globals[name] then return true end
  if ctx.builders and ctx.builders[key] then return true end
  for _, builder in ipairs(added_builders or {}) do
    if builder.key == key then return true end
  end
  return false
end

function M.analyze(statement, ctx, added_builders)
  if not ctx.in_warp then return {} end
  if infer.body_may_yield(statement.body, ctx.procedures_by_key) then return {} end
  local state = {
    access = {}, order = {}, numeric = {}, writes = {}, non_number_write = {},
    may_be_nan = {}, callee_touched = {}, unsafe = false,
  }
  scan_loop(statement, ctx, state)
  if state.unsafe then return {} end
  local outside = {}
  if ctx.root_body then
    for _, stmt in ipairs(ctx.root_body) do
      scan_outside(stmt, statement, ctx, outside)
    end
  else
    return {}
  end
  local result = {}
  for _, entry in ipairs(state.order) do
    local key = entry.key
    if entry.hot and not outside[key] and not state.callee_touched[key] and
        not excluded_key(ctx, entry.owner, entry.name, added_builders) then
      local shared = entry.owner == 'local' and CLASS.active_number[entry.name] == true and
        (emit_util.active_finite_locals or {})[entry.name] == true
      local numeric = state.numeric[key] == true
      local need_num = numeric and not shared
      if not (state.non_number_write[key] and (need_num or shared)) then
        ctx.used_names = ctx.used_names or {}
        local base = sanitize_identifier(entry.name, 'var')
        local raw_local = unique_identifier(base, ctx.used_names)
        local num_local = nil
        if shared then
          num_local = raw_local
        elseif need_num then
          num_local = unique_identifier(base .. '_num', ctx.used_names)
        end
        result[#result + 1] = {
          owner = entry.owner, name = entry.name, key = key,
          raw_local = raw_local, num_local = num_local,
          shared = shared, need_num = need_num, numeric = numeric,
          written = state.writes[key] == true,
          may_be_nan = state.may_be_nan[key] == true,
        }
      end
    end
  end
  return result
end

local function raw_read_text(ctx, entry)
  local base = var_owner_text(ctx, entry.owner)
  return field_access(base .. '.vars_raw', entry.name)
end

local function num_read_text(ctx, entry)
  local base = var_owner_text(ctx, entry.owner)
  return field_access(base .. '.n', entry.name)
end

function M.pre_lines(entries, depth, ctx)
  local p = pad(depth)
  local lines = {}
  for _, entry in ipairs(entries) do
    if entry.written then
      lines[#lines + 1] = p .. 'local ' .. entry.raw_local .. ' = ' .. raw_read_text(ctx, entry)
      if entry.need_num then
        lines[#lines + 1] = p .. 'local ' .. entry.num_local .. ' = ' .. num_read_text(ctx, entry)
      end
    else
      if entry.used_raw or entry.used_num then
        lines[#lines + 1] = p .. 'local ' .. entry.raw_local .. ' = ' .. raw_read_text(ctx, entry)
      end
      if entry.need_num and entry.used_num then
        lines[#lines + 1] = p .. 'local ' .. entry.num_local .. ' = ' .. num_read_text(ctx, entry)
      end
    end
  end
  return lines
end

function M.post_lines(entries, depth, ctx, statement)
  if statement and statement.k == 'forever' then return {} end
  local p = pad(depth)
  local lines = {}
  for _, entry in ipairs(entries) do
    if entry.written then
      local base = var_owner_text(ctx, entry.owner)
      local numeric_value = entry.shared and entry.raw_local or
        (entry.need_num and entry.num_local or entry.raw_local)
      if entry.owner == 'local' and CLASS.active_no_raw[entry.name] and not entry.may_be_nan then
        lines[#lines + 1] = p .. field_access(base .. '.n', entry.name) .. ' = ' .. numeric_value
      elseif entry.shared then
        lines[#lines + 1] = p .. field_access(base .. '.n', entry.name) .. ' = ' .. entry.raw_local
        lines[#lines + 1] = p .. field_access(base .. '.vars_raw', entry.name) .. ' = ' .. entry.raw_local
      elseif entry.need_num then
        lines[#lines + 1] = p .. field_access(base .. '.n', entry.name) .. ' = ' .. entry.num_local
        lines[#lines + 1] = p .. field_access(base .. '.vars_raw', entry.name) .. ' = ' .. entry.raw_local
      else
        lines[#lines + 1] = p .. field_access(base .. '.vars_raw', entry.name) .. ' = ' .. entry.raw_local
      end
    end
  end
  return lines
end

function M.write_lines(promoted, statement, source, value, p, ctx, kind)
  local lines = { p .. promoted.raw_local .. ' = ' .. value }
  if not promoted.shared and promoted.need_num then
    local literal_number
    if type(source) == 'table' and source.k == 'lit' and type(source.value) == 'string' then
      local number = js_number(source.value)
      if number ~= nil and number == number and number ~= math.huge and number ~= -math.huge then
        literal_number = number
      end
    end
    if literal_number ~= nil then
      lines[#lines + 1] = p .. promoted.num_local .. ' = ' .. lua_value(literal_number)
    else
      local is_number = kind == 'changevar' or infer.expr_is_number_value(source,
        ctx.numeric_locals or {}, ctx.numeric_globals or {},
        CLASS.active_strict, CLASS.global_strict, CLASS.active_number, CLASS.global_number)
      if is_number then
        if CLASS.may_be_nan(source) then
          lines[#lines + 1] = p .. promoted.num_local .. ' = ' .. promoted.raw_local ..
            ' ~= ' .. promoted.raw_local .. ' and 0 or ' .. promoted.raw_local
        else
          lines[#lines + 1] = p .. promoted.num_local .. ' = ' .. promoted.raw_local
        end
      else
        lines[#lines + 1] = p .. promoted.num_local .. ' = to_number(' .. promoted.raw_local .. ')'
      end
    end
  end
  return lines
end

function M.foreach_promoted_lines(promoted, statement, list_value, count_text, p, len_text)
  local lines
  local source_is_number = false
  local source_may_be_nan = false
  if list_value then
    lines = { p .. 'for i = 1, ' .. (len_text or ('#' .. list_value)) .. ' do',
              p .. '  ' .. promoted.raw_local .. ' = ' .. list_value .. '[i]' }
    if not promoted.shared and promoted.need_num then
      local list = statement.list_expr
      if type(list) == 'table' and list.k == 'list' then
        source_is_number = S.list_is_number(list.owner, list.name)
        source_may_be_nan = source_is_number and
          not (emit_util.list_is_finite(list.owner, list.name) or
            emit_util.list_is_nan_free(list.owner, list.name))
      end
    end
  else
    lines = { p .. 'for i = 1, ' .. count_text .. ' do',
              p .. '  ' .. promoted.raw_local .. ' = i' }
    source_is_number = true
  end
  if not promoted.shared and promoted.need_num then
    if source_is_number then
      if source_may_be_nan then
        lines[#lines + 1] = p .. '  ' .. promoted.num_local .. ' = ' .. promoted.raw_local ..
          ' ~= ' .. promoted.raw_local .. ' and 0 or ' .. promoted.raw_local
      else
        lines[#lines + 1] = p .. '  ' .. promoted.num_local .. ' = ' .. promoted.raw_local
      end
    else
      lines[#lines + 1] = p .. '  ' .. promoted.num_local .. ' = to_number(' .. promoted.raw_local .. ')'
    end
  end
  return lines
end

return M
