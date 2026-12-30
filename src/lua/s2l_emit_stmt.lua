-- Statement/body emission, loop/if helpers, string-builder loop rewriting,
-- statement-level CSE, fresh context names, and list clear lines.

local S = require("s2l_state"); local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local CLASS = S.CLASS
local emit_util = S.emit_util
local util = require("s2l_util")
local pad = util.pad
local lua_string = util.lua_string
local field_access = util.field_access
local method_text = util.method_text
local numeric_method_arg = util.numeric_method_arg
local truthy = util.truthy
local sanitize_identifier = util.sanitize_identifier
local unique_identifier = util.unique_identifier
local ast = require("s2l_ast")
local bin, var, lit = ast.bin, ast.var, ast.lit
local types = require("s2l_types")
local static_type = types.static_type
local num_form_is_number = types.num_form_is_number
local var_is_numeric = types.var_is_numeric
local emit_expr_mod = require("s2l_emit_expr")
local emit_expr = emit_expr_mod.emit_expr
local emit_cache = require("s2l_emit_cache")
local var_owner_text = emit_cache.var_owner_text
local var_text = emit_cache.var_text
local infer = require("s2l_infer").infer
local fold = require("s2l_fold")
local fold_expr = fold.fold_expr
local ranges = require("s2l_ranges")
local emit_splitter = require("s2l_emit_splitter")
local loop_limits = require("s2l_emit_loop")
local repeat_limit = loop_limits.repeat_limit
local foreach_limit = loop_limits.foreach_limit
local list_len_text = loop_limits.list_len_text
local compact = require("s2l_emit_compact")
local emit_locals = require("s2l_emit_locals")
local emit_strided = require("s2l_emit_strided")
local M = {}
local EMPTY_LINES = {}
local RECEIVER_METHOD_CALLS = { broadcast = true, broadcast_and_wait = true, wait = true, stop_all = true, stop_this_script = true, stop_other_scripts = true, reset_timer = true, ask_and_wait = true, create_clone = true, delete_clone = true, set_drag_mode = true, show_variable = true, hide_variable = true, show_list = true, hide_list = true }
local emit_stmt, emit_body

local function emit_loop_body(body, depth, ctx)
  local lines = emit_body(body, depth, ctx)
  if ctx.in_warp then
    -- A warp loop still consumes warp budget at its back-edge; when the trace
    -- run spends it, cached variables flush, the frame yields and they reload.
    -- A loop whose body cannot yield (including calls to non-yielding
    -- procedures) runs to completion within one frame, so the trace-only
    -- guard is dead and is omitted.
    if infer.body_may_yield(body, ctx.procedures_by_key) then
      local p = pad(depth)
      lines[#lines + 1] = p .. 'if ' .. method_text(ctx.receiver, 'warp_tick', {}) .. ' then'
      if ctx.cached_vars then
        ctx.warp_yield_used = true
        lines[#lines + 1] = pad(depth + 1) .. '--[[s2l_warp_yield]]'
      else
        lines[#lines + 1] = pad(depth + 1) .. method_text(ctx.receiver, 'yield', {})
      end
      lines[#lines + 1] = p .. 'end'
    end
  else
    lines[#lines + 1] = pad(depth) .. method_text(ctx.receiver, 'yield', {})
  end
  return lines
end

local function emit_if(statement, depth, ctx)
  if ctx.opt >= 2 then
    local condition = statement.cond
    if condition.k ~= 'lit' then condition = fold_expr(condition) end
    if condition.k == 'lit' then
      local branch = truthy(condition.value) and statement.body or statement.orelse
      return emit_body(branch, depth, ctx)
    end
  end
  local p = pad(depth)
  local orelse = statement.orelse
  if not (orelse ~= nil and #orelse == 1 and type(orelse[1]) == 'table' and orelse[1].k == 'if') then
    local lines = { p .. 'if ' .. emit_expr(statement.cond, ctx) .. ' then' }
    local body_lines = emit_body(statement.body, depth + 1, ctx)
    for i = 1, #body_lines do lines[#lines + 1] = body_lines[i] end
    if orelse ~= nil and #orelse > 0 then
      lines[#lines + 1] = p .. 'else'
      local else_lines = emit_body(orelse, depth + 1, ctx)
      for i = 1, #else_lines do lines[#lines + 1] = else_lines[i] end
    end
    lines[#lines + 1] = p .. 'end'
    return lines
  end
  local branches = { { cond = statement.cond, body = statement.body } }
  while #orelse == 1 and type(orelse[1]) == 'table' and orelse[1].k == 'if' do
    local nested = orelse[1]
    branches[#branches + 1] = { cond = nested.cond, body = nested.body, comments = nested.comments }
    orelse = nested.orelse or {}
  end
  local lines = { p .. 'if ' .. emit_expr(branches[1].cond, ctx) .. ' then' }
  for _, line in ipairs(emit_body(branches[1].body, depth + 1, ctx)) do lines[#lines + 1] = line end
  for i = 2, #branches do
    if branches[i].comments then
      for _, line in ipairs(emit_util.comment_list_lines(branches[i].comments, depth)) do lines[#lines + 1] = line end
    end
    lines[#lines + 1] = p .. 'elseif ' .. emit_expr(branches[i].cond, ctx) .. ' then'
    for _, line in ipairs(emit_body(branches[i].body, depth + 1, ctx)) do lines[#lines + 1] = line end
  end
  if #orelse > 0 then
    lines[#lines + 1] = p .. 'else'
    for _, line in ipairs(emit_body(orelse, depth + 1, ctx)) do lines[#lines + 1] = line end
  end
  lines[#lines + 1] = p .. 'end'
  return lines
end

-- -- string-builder loops ----------------------------------------------------
--
-- Scratch has no mutable strings, so a script that builds one character at a
-- time (`set text to join(text, letter)`) emits a join per character. Lua's
-- `..` copies both operands, which makes that loop quadratic: Mast 3D's
-- texture decoder spends seconds copying a 100 KB string one byte at a time.
-- A loop whose only writes to a variable are appends and string resets is
-- rewritten to collect the pieces in a table and `table.concat` them at the
-- reads and at loop exit. The rewrite is limited to warp loops (no injected
-- yield) and syncs the variable around calls, stops and explicit yields, so
-- the variable's value is unchanged at every point another script can see it.

local SB = {}
SB.cse_key = emit_expr_mod.cse_key

SB.yielding = infer.YIELDING

function SB.key(owner, name)
  return owner .. '\0' .. name
end

function SB.append_rhs(value, owner, name)
  if type(value) == 'table' and value.k == 'bin' and value.op == '..' and
      type(value.left) == 'table' and value.left.k == 'var' and
      value.left.owner == owner and value.left.name == name then
    return value.right
  end
  return nil
end

function SB.value_expr(expr, ctx)
  if emit_util.expr_is_string(expr, ctx) then
    return emit_expr(expr, ctx)
  end
  return 'join("", ' .. emit_expr(expr, ctx) .. ')'
end

function SB.empty_setvar(stmt, owner, name)
  return type(stmt) == 'table' and stmt.k == 'setvar' and stmt.owner == owner and
    stmt.name == name and type(stmt.value) == 'table' and stmt.value.k == 'lit' and
    stmt.value.value == ''
end

function SB.analyze(body, ctx, existing)
  local state, order = {}, {}
  local function entry_for(owner, name)
    local key = SB.key(owner, name)
    if existing and existing[key] then return nil end
    local entry = state[key]
    if not entry then
      entry = { owner = owner, name = name, key = key, appends = 0, bad = false }
      state[key] = entry
      order[#order + 1] = entry
    end
    return entry
  end
  local function mark_expr(expr, bad)
    ast.walk_expr(expr, function(node)
      if node.k == 'var' then
        local entry = entry_for(node.owner, node.name)
        if entry and bad then entry.bad = true end
      end
    end)
  end
  local function visit_list(list)
    for _, stmt in ipairs(list or {}) do
      local k = stmt.k
      if k == 'setvar' then
        local entry = entry_for(stmt.owner, stmt.name)
        local rhs = SB.append_rhs(stmt.value, stmt.owner, stmt.name)
        if entry and rhs ~= nil then
          entry.appends = entry.appends + 1
          mark_expr(rhs, false)
        else
          if entry and static_type(stmt.value) ~= 'string' then entry.bad = true end
          mark_expr(stmt.value, false)
        end
      elseif k == 'changevar' then
        local entry = entry_for(stmt.owner, stmt.name)
        if entry then entry.bad = true end
        mark_expr(stmt.value, false)
      elseif k == 'if' then
        mark_expr(stmt.cond, false)
        visit_list(stmt.body)
        visit_list(stmt.orelse)
      elseif k == 'repeat' then
        mark_expr(stmt.count, false)
        visit_list(stmt.body)
      elseif k == 'forever' then
        visit_list(stmt.body)
      elseif k == 'repeat_until' or k == 'while' then
        mark_expr(stmt.cond, false)
        visit_list(stmt.body)
      elseif k == 'foreach' then
        local entry = entry_for(stmt.owner, stmt.name)
        if entry then entry.bad = true end
        if stmt.list_expr then mark_expr(stmt.list_expr, false) end
        if stmt.count_expr then mark_expr(stmt.count_expr, false) end
        visit_list(stmt.body)
      elseif k == 'wait_until' then
        mark_expr(stmt.cond, true)
      elseif k == 'call' or k == 'method' then
        local yielding = SB.yielding[stmt.name] == true
        for _, arg in ipairs(stmt.args or {}) do mark_expr(arg, yielding) end
      elseif k == 'tcall' or k == 'callproc' then
        for _, arg in ipairs(stmt.args or {}) do mark_expr(arg, false) end
      elseif k == 'assign' then
        mark_expr(stmt.target, false)
        mark_expr(stmt.value, false)
      elseif k == 'compact' then
        mark_expr(stmt.cond, true)
      end
    end
  end
  visit_list(body)
  local candidates = {}
  for _, entry in ipairs(order) do
    if entry.appends > 0 and not entry.bad and
        not var_is_numeric({ owner = entry.owner, name = entry.name }, ctx) then
      candidates[#candidates + 1] = entry
    end
  end
  return candidates
end

function SB.local_name(ctx)
  if not ctx.builder_names then ctx.builder_names = {} end
  local used = ctx.builder_names
  local n = 1
  while true do
    local name = n == 1 and '_sb' or ('_sb' .. n)
    local clash = used[name] or (ctx.param_names and ctx.param_names[name])
    if not clash then
      used[name] = true
      return name
    end
    n = n + 1
  end
end

SB.unsafe_calls = {
  broadcast = true, broadcast_and_wait = true, create_clone = true,
  create_clone_of = true, delete_clone = true, wait = true, wait_until = true,
  glide_to = true, glide_to_xy = true, say_for = true, think_for = true,
  ask_and_wait = true, play_sound_until_done = true, of = true, get_var = true,
  get = true, change = true, set_var = true, show_variable = true,
  hide_variable = true, show_list = true, hide_list = true,
}

local LEAF_KINDS = { lit = true, var = true, hex = true, param = true, list = true, prop = true }
function SB.cse_collect(node, counts, order, ctx)
  if type(node) ~= 'table' then return end
  local k = node.k
  if LEAF_KINDS[k] then return end
  if k == 'call' then
    local key = SB.cse_key(node)
    if key ~= nil then
      local folded = ctx.opt >= 1 and fold_expr(node) or node
      if type(folded) == 'table' and folded.k == 'call' and folded.name == node.name then
        if counts[key] == nil then
          counts[key] = 1
          order[#order + 1] = { key = key, node = node }
        else
          counts[key] = counts[key] + 1
        end
      end
    end
    for _, arg in ipairs(node.args or {}) do SB.cse_collect(arg, counts, order, ctx) end
  elseif k == 'if' then
    SB.cse_collect(node.cond, counts, order, ctx)
    for _, inner in ipairs(node.body or {}) do SB.cse_collect(inner, counts, order, ctx) end
    for _, inner in ipairs(node.orelse or {}) do SB.cse_collect(inner, counts, order, ctx) end
  elseif k == 'repeat' then
    SB.cse_collect(node.count, counts, order, ctx)
    for _, inner in ipairs(node.body or {}) do SB.cse_collect(inner, counts, order, ctx) end
  elseif k == 'forever' then
    for _, inner in ipairs(node.body or {}) do SB.cse_collect(inner, counts, order, ctx) end
  elseif k == 'repeat_until' or k == 'while' then
    SB.cse_collect(node.cond, counts, order, ctx)
    for _, inner in ipairs(node.body or {}) do SB.cse_collect(inner, counts, order, ctx) end
  elseif k == 'wait_until' then SB.cse_collect(node.cond, counts, order, ctx)
  elseif k == 'foreach' then
    SB.cse_collect(node.list_expr, counts, order, ctx)
    SB.cse_collect(node.count_expr, counts, order, ctx)
    for _, inner in ipairs(node.body or {}) do SB.cse_collect(inner, counts, order, ctx) end
  elseif k == 'setvar' or k == 'changevar' then SB.cse_collect(node.value, counts, order, ctx)
  elseif k == 'assign' then
    SB.cse_collect(node.target, counts, order, ctx); SB.cse_collect(node.value, counts, order, ctx)
  elseif k == 'method' or k == 'tcall' or k == 'callproc' then
    for _, arg in ipairs(node.args or {}) do SB.cse_collect(arg, counts, order, ctx) end
  elseif k == 'bin' or k == 'coalesce' then
    SB.cse_collect(node.left, counts, order, ctx); SB.cse_collect(node.right, counts, order, ctx)
  elseif k == 'un' or k == 'bool' or k == 'len' then SB.cse_collect(node.value, counts, order, ctx)
  elseif k == 'index' then
    SB.cse_collect(node.base, counts, order, ctx); SB.cse_collect(node.index, counts, order, ctx)
  elseif k == 'listr' then
    SB.cse_collect(node.list, counts, order, ctx); SB.cse_collect(node.idx, counts, order, ctx)
  elseif k == 'table' then
    for _, item in ipairs(node.items or {}) do SB.cse_collect(item, counts, order, ctx) end
  end
end

local CSE_LIST_MUTATORS = { list_set = true, list_add = true, list_delete = true, list_insert = true, list_remove = true, list_delete_all = true, list_replace = true, insert = true, remove = true }

local function cse_list_write(node, state) local arg = node.args and node.args[1]; if arg and arg.k == 'list' then state.list_writes[arg.owner .. '\0' .. arg.name] = true else state.list_writes_any = true end end

function SB.cse_writes(node, writes, state)
  if type(node) ~= 'table' then return end
  local k = node.k
  if k == 'setvar' or k == 'changevar' then
    writes[node.owner .. '\0' .. node.name] = true
    SB.cse_writes(node.value, writes, state)
  elseif k == 'assign' then
    if type(node.target) == 'table' and node.target.k == 'var' then
      writes[node.target.owner .. '\0' .. node.target.name] = true
    end
    SB.cse_writes(node.value, writes, state)
  elseif k == 'compact' then
    state.unsafe = true
  elseif k == 'foreach' then
    writes[node.owner .. '\0' .. node.name] = true
    SB.cse_writes(node.list_expr, writes, state)
    SB.cse_writes(node.count_expr, writes, state)
    for _, inner in ipairs(node.body or {}) do SB.cse_writes(inner, writes, state) end
  elseif k == 'callproc' or k == 'wait_until' then state.unsafe = true
  elseif k == 'call' or k == 'method' then
    if SB.yielding[node.name] or node.name == 'stop_this_script' or node.name == 'stop_all' then state.unsafe = true end
    if CSE_LIST_MUTATORS[node.name] then cse_list_write(node, state) end
    for _, arg in ipairs(node.args or {}) do SB.cse_writes(arg, writes, state) end
  elseif k == 'tcall' then
    if CSE_LIST_MUTATORS[node.name] then cse_list_write(node, state) end
    for _, arg in ipairs(node.args or {}) do SB.cse_writes(arg, writes, state) end
  elseif k == 'if' then
    SB.cse_writes(node.cond, writes, state)
    for _, inner in ipairs(node.body or {}) do SB.cse_writes(inner, writes, state) end
    for _, inner in ipairs(node.orelse or {}) do SB.cse_writes(inner, writes, state) end
  elseif k == 'repeat' or k == 'forever' or k == 'repeat_until' or k == 'while' then
    state.unsafe = true
    SB.cse_writes(node.count, writes, state); SB.cse_writes(node.cond, writes, state)
    for _, inner in ipairs(node.body or {}) do SB.cse_writes(inner, writes, state) end
  elseif k == 'bin' or k == 'coalesce' then
    SB.cse_writes(node.left, writes, state); SB.cse_writes(node.right, writes, state)
  elseif k == 'un' or k == 'bool' or k == 'len' then SB.cse_writes(node.value, writes, state)
  elseif k == 'index' then
    SB.cse_writes(node.base, writes, state); SB.cse_writes(node.index, writes, state)
  elseif k == 'listr' then
    SB.cse_writes(node.list, writes, state); SB.cse_writes(node.idx, writes, state)
  elseif k == 'table' then
    for _, item in ipairs(node.items or {}) do SB.cse_writes(item, writes, state) end
  end
end

function SB.cse_local_name(ctx)
  if not ctx.cse_names then ctx.cse_names = {} end
  local used = ctx.cse_names
  local n = ctx.cse_count or 0
  while true do
    n = n + 1
    local name = '_cse' .. n
    if not used[name] and not (ctx.param_names and ctx.param_names[name]) then
      used[name] = true
      ctx.cse_count = n
      return name
    end
  end
end

local function leaf_expr(expr)
  return type(expr) ~= 'table' or LEAF_KINDS[expr.k] == true
end
function SB.cse_prepare(statement, depth, ctx)
  local saved = ctx.cse
  if ctx.opt < 1 then return EMPTY_LINES, saved end
  local k = statement.k
  if k == 'repeat' or k == 'forever' or k == 'repeat_until' or k == 'while' or
      k == 'wait_until' or k == 'callproc' then
    return EMPTY_LINES, saved
  end
  if (k == 'call' or k == 'method') and
      (SB.yielding[statement.name] or statement.name == 'stop_this_script' or
        statement.name == 'stop_all') then
    return EMPTY_LINES, saved
  end
  if k == 'setvar' or k == 'changevar' then
    if leaf_expr(statement.value) then return EMPTY_LINES, saved end
  elseif k == 'assign' then
    if leaf_expr(statement.target) and leaf_expr(statement.value) then return EMPTY_LINES, saved end
  elseif k == 'call' or k == 'method' or k == 'tcall' then
    local args = statement.args
    local nested = false
    if args then
      for i = 1, #args do
        if not leaf_expr(args[i]) then nested = true break end
      end
    end
    if not nested then return EMPTY_LINES, saved end
  end
  local counts, order = {}, {}
  SB.cse_collect(statement, counts, order, ctx)
  local candidates = {}
  for _, entry in ipairs(order) do
    if counts[entry.key] >= 2 then candidates[#candidates + 1] = entry end
  end
  if #candidates == 0 then return EMPTY_LINES, saved end
  local writes, state = {}, { list_writes = {} }
  SB.cse_writes(statement, writes, state)
  if state.unsafe then return EMPTY_LINES, saved end
  local chosen = {}
  for _, entry in ipairs(candidates) do
    if #chosen >= 4 then break end
    if saved == nil or saved[entry.key] == nil then
      local ok = true
      if entry.node.name == 'list_index_of' then
        local arg = entry.node.args and entry.node.args[1]
        ok = not state.list_writes_any and (arg and arg.k == 'list' and not state.list_writes[arg.owner .. '\0' .. arg.name] or (not arg or arg.k ~= 'list') and next(state.list_writes) == nil)
      end
      for _, arg in ipairs(entry.node.args or {}) do
        if arg.k == 'var' then
          if writes[arg.owner .. '\0' .. arg.name] then ok = false break end
          if ctx.builders and ctx.builders[SB.key(arg.owner, arg.name)] then ok = false break end
        end
      end
      if ok then chosen[#chosen + 1] = entry end
    end
  end
  if #chosen == 0 then return EMPTY_LINES, saved end
  local p = pad(depth)
  local lines = {}
  local map = {}
  if saved ~= nil then
    for k, v in pairs(saved) do map[k] = v end
  end
  for _, entry in ipairs(chosen) do
    local name = SB.cse_local_name(ctx)
    lines[#lines + 1] = p .. 'local ' .. name .. ' = ' .. emit_expr(entry.node, ctx)
    map[entry.key] = name
  end
  ctx.cse = map
  return lines, saved
end
function SB.sync_lines(ctx, p)
  local builders = ctx.builders_list
  if not builders or #builders == 0 then return EMPTY_LINES end
  local lines = {}
  for _, b in ipairs(builders) do
    lines[#lines + 1] = p .. var_owner_text(ctx, b.owner) .. ':set_var(' ..
      lua_string(b.name) .. ', table.concat(' .. b.local_name .. '))'
  end
  return lines
end

function SB.reload_lines(ctx, p)
  local builders = ctx.builders_list
  if not builders or #builders == 0 then return EMPTY_LINES end
  local lines = {}
  for _, b in ipairs(builders) do
    local value = var_text(ctx, b.owner, b.name)
    if emit_util.var_is_string(b.owner, b.name) then
      lines[#lines + 1] = p .. b.local_name .. ' = { ' .. value .. ' }'
    else
      lines[#lines + 1] = p .. b.local_name .. ' = { join("", ' .. value .. ') }'
    end
  end
  return lines
end

function SB.emit_loop(statement, depth, ctx, header, close_line)
  local p = pad(depth)
  local added = {}
  local saved_map, saved_list = ctx.builders, ctx.builders_list
  if ctx.in_warp then
    local loop_var_key = statement.k == 'foreach' and
      SB.key(statement.owner, statement.name) or nil
    for _, entry in ipairs(SB.analyze(statement.body, ctx, saved_map)) do
      if entry.key ~= loop_var_key then
        added[#added + 1] = {
          key = entry.key, owner = entry.owner, name = entry.name,
          local_name = SB.local_name(ctx),
        }
      end
    end
  end
  if #added > 0 then
    local map, list = {}, {}
    for _, b in ipairs(saved_list or {}) do list[#list + 1] = b end
    if saved_map then
      for k, b in pairs(saved_map) do map[k] = b end
    end
    for _, b in ipairs(added) do
      map[b.key] = b
      list[#list + 1] = b
    end
    ctx.builders, ctx.builders_list = map, list
  end
  local promote = emit_locals
  local promoted = promote.analyze(statement, ctx, added)
  local saved_promoted, saved_entries = ctx.promoted, ctx.promoted_entries
  if #promoted > 0 then
    local map = {}
    if saved_promoted then
      for k, v in pairs(saved_promoted) do map[k] = v end
    end
    local entries = {}
    for _, entry in ipairs(saved_entries or {}) do entries[#entries + 1] = entry end
    for _, entry in ipairs(promoted) do
      map[entry.key] = entry
      entries[#entries + 1] = entry
    end
    ctx.promoted, ctx.promoted_entries = map, entries
  end
  local len_plan = loop_limits.hoist_list_lengths(statement, ctx, type(header) == 'table')
  local saved_len_locals, len_lines = ctx.list_len_locals, {}
  if len_plan then
    local map = {}
    if saved_len_locals then
      for k, v in pairs(saved_len_locals) do map[k] = v end
    end
    for _, entry in ipairs(len_plan) do
      map[entry.key] = entry.local_name
      len_lines[#len_lines + 1] = p .. 'local ' .. entry.local_name .. ' = #' .. entry.list_text
    end
    ctx.list_len_locals = map
  end
  local saved_range = ctx.range
  local body_lines = emit_loop_body(statement.body, depth + 1, ctx)
  ctx.range = saved_range
  local header_lines
  if type(header) == 'function' then
    header_lines = header(ctx)
  elseif type(header) == 'table' then
    header_lines = header
  else
    header_lines = { header }
  end
  ctx.list_len_locals = saved_len_locals
  local pre, post = {}, {}
  for _, line in ipairs(promote.pre_lines(promoted, depth, ctx)) do pre[#pre + 1] = line end
  for _, line in ipairs(promote.post_lines(promoted, depth, ctx, statement)) do post[#post + 1] = line end
  for _, b in ipairs(added) do
    if SB.empty_setvar(ctx.prev_stmt, b.owner, b.name) then
      pre[#pre + 1] = p .. 'local ' .. b.local_name .. ' = {}'
    elseif emit_util.var_is_string(b.owner, b.name) then
      pre[#pre + 1] = p .. 'local ' .. b.local_name .. ' = { ' ..
        var_text(ctx, b.owner, b.name) .. ' }'
    else
      pre[#pre + 1] = p .. 'local ' .. b.local_name .. ' = { join("", ' ..
        var_text(ctx, b.owner, b.name) .. ') }'
    end
    post[#post + 1] = p .. var_owner_text(ctx, b.owner) .. ':set_var(' ..
      lua_string(b.name) .. ', table.concat(' .. b.local_name .. '))'
  end
  local lines = {}
  for _, line in ipairs(pre) do lines[#lines + 1] = line end
  for _, line in ipairs(len_lines) do lines[#lines + 1] = line end
  for _, line in ipairs(header_lines) do lines[#lines + 1] = line end
  for _, line in ipairs(body_lines) do lines[#lines + 1] = line end
  lines[#lines + 1] = close_line
  for _, line in ipairs(post) do lines[#lines + 1] = line end
  ctx.builders, ctx.builders_list = saved_map, saved_list
  ctx.promoted, ctx.promoted_entries = saved_promoted, saved_entries
  return lines
end

function emit_util.fresh_ctx_name(ctx, base)
  ctx.used_names = ctx.used_names or {}
  local index = ctx.name_counter or 0
  local name
  repeat
    index = index + 1
    name = base .. index
  until not ctx.used_names[name]
  ctx.name_counter = index
  ctx.used_names[name] = true
  return name
end

function emit_util.list_clear_lines(list_node, depth, ctx)
  if type(list_node) ~= 'table' or list_node.k ~= 'list' then return nil end
  local p = pad(depth)
  local text = emit_expr(list_node, ctx)
  -- The runtime clears in place, so a hoisted list alias keeps naming the
  -- same table, and the reverse direction maps the loop back to delete-all.
  return { p .. 'for i = #' .. text .. ', 1, -1 do ' .. text .. '[i] = nil end' }
end

local function list_is_searched(node)
  if type(node) ~= 'table' or node.k ~= 'list' then return false end
  local searched = emit_util.active_searched_lists
  if searched == nil then return false end
  if node.owner == 'global' then
    return searched.global[node.name] == true
  elseif node.owner == 'local' then
    return searched.local_lists[node.name] == true
  end
  return false
end
local function emit_stmt_impl(statement, depth, ctx)
  local p = pad(depth)
  local k = statement.k
  if k == 'compact' then return compact.emit(statement, depth, ctx) end
  if k == 'call' then
    if statement.name == 'unknown_procedure' then
      local lines = {}
      for _, arg in ipairs(statement.args or {}) do
        if not emit_util.expr_without_random(arg) then
          lines[#lines + 1] = p .. 'do local _ = ' .. emit_expr(arg, ctx) .. ' end'
        end
      end
      return lines
    end
    if statement.name == 'list_delete_all' then
      local lines = emit_util.list_clear_lines((statement.args or {})[1], depth, ctx)
      if lines then return lines end
    end
    if statement.name == 'list_set' and #(statement.args or {}) >= 3 then
      local list_node, idx, value = statement.args[1], statement.args[2], statement.args[3]
      if type(list_node) == 'table' and list_node.k == 'list' and
          not list_is_searched(list_node) and
          emit_util.expr_without_random(idx) and emit_util.expr_without_random(value) then
        local index_text
        if emit_util.integer_shaped(idx) then
          index_text = emit_expr(idx, ctx, 0, 'num')
        elseif static_type(idx) == 'number' then
          if ranges.expr_is_integer(idx, ctx) then
            index_text = emit_expr(idx, ctx, 0, 'num')
          else
            index_text = 'math.floor(' .. emit_expr(idx, ctx, 0, 'num') .. ')'
          end
        end
        if index_text then
          local list_text_value = emit_expr(list_node, ctx)
          local saved_range = ctx.range
          if statement._range_checked then ctx.range = statement._range_checked end
          local value_text = emit_expr(value, ctx)
          ctx.range = saved_range
          local in_range, lo_ok, hi_ok = ranges.index_bounds(list_node.owner, list_node.name, idx, ctx)
          local len_value = list_len_text(list_node, ctx) or ('#' .. list_text_value)
          local literal_index = emit_util.integer_literal(idx)
          if literal_index ~= nil and literal_index >= 1 then
            local k_text = tostring(literal_index)
            if in_range then
              return { p .. list_text_value .. '[' .. k_text .. '] = ' .. value_text }
            end
            return { p .. 'if ' .. len_value .. ' >= ' .. k_text .. ' then ' ..
              list_text_value .. '[' .. k_text .. '] = ' .. value_text .. ' end' }
          end
          local function cond_text(expr_text)
            if lo_ok and hi_ok then return nil end
            if lo_ok then return expr_text .. ' <= ' .. len_value end
            if hi_ok then return expr_text .. ' >= 1' end
            return expr_text .. ' >= 1 and ' .. expr_text .. ' <= ' .. len_value
          end
          if emit_util.expr_repeatable(idx) then
            local cond = cond_text(index_text)
            if cond == nil then
              return { p .. list_text_value .. '[' .. index_text .. '] = ' .. value_text }
            end
            return { p .. 'if ' .. cond .. ' then ' .. list_text_value .. '[' ..
              index_text .. '] = ' .. value_text .. ' end' }
          end
          local temp = emit_util.fresh_ctx_name(ctx, '_s2l_idx')
          local cond = cond_text(temp)
          if cond == nil then
            return {
              p .. 'do',
              p .. '  local ' .. temp .. ' = ' .. index_text,
              p .. '  ' .. list_text_value .. '[' .. temp .. '] = ' .. value_text,
              p .. 'end',
            }
          end
          return {
            p .. 'do',
            p .. '  local ' .. temp .. ' = ' .. index_text,
            p .. '  if ' .. cond .. ' then ' .. list_text_value .. '[' .. temp ..
              '] = ' .. value_text .. ' end',
            p .. 'end',
          }
        end
      end
    end
    if statement.name == 'list_remove' and #(statement.args or {}) >= 2 then
      local list_node, idx = statement.args[1], statement.args[2]
      if type(list_node) == 'table' and list_node.k == 'list' and
          num_form_is_number(idx) and emit_util.expr_without_random(idx) then
        local list_value = emit_expr(list_node, ctx)
        local len_value = list_len_text(list_node, ctx) or ('#' .. list_value)
        local literal_index = emit_util.integer_literal(idx)
        if literal_index ~= nil then
          if literal_index >= 1 then
            local k_text = tostring(literal_index)
            return { p .. 'if ' .. len_value .. ' >= ' .. k_text ..
              ' then table.remove(' .. list_value .. ', ' .. k_text .. ') end' }
          end
        else
          local index_text = 'math.floor(' .. emit_expr(idx, ctx, 0, 'num') .. ')'
          if emit_util.expr_repeatable(idx) then
            return { p .. 'if ' .. index_text .. ' >= 1 and ' .. index_text ..
              ' <= ' .. len_value .. ' then table.remove(' .. list_value .. ', ' ..
              index_text .. ') end' }
          end
          local temp = emit_util.fresh_ctx_name(ctx, '_s2l_idx')
          return {
            p .. 'do',
            p .. '  local ' .. temp .. ' = ' .. index_text,
            p .. '  if ' .. temp .. ' >= 1 and ' .. temp .. ' <= ' .. len_value ..
              ' then table.remove(' .. list_value .. ', ' .. temp .. ') end',
            p .. 'end',
          }
        end
      end
    end
    if statement.name == 'stop_this_script' and ctx.in_procedure then
      return emit_util.cache_boundary_lines(ctx, depth, { p .. ((ctx.opt < 2 and ctx.stmt_has_following) and 'do return end' or 'return') }, 'flush_exit')
    end
    local parts = {}
    local args = statement.args
    for i = 1, #args do parts[#parts + 1] = emit_expr(args[i], ctx) end
    local line
    if RECEIVER_METHOD_CALLS[statement.name] then
      line = p .. method_text(ctx.receiver, statement.name, parts)
    else
      line = p .. statement.name .. '(' .. table.concat(parts, ', ') .. ')'
    end
    local lines
    if statement.name == 'stop_this_script' or statement.name == 'stop_all' then
      local sync = SB.sync_lines(ctx, p)
      if #sync > 0 then
        sync[#sync + 1] = line
        lines = sync
      end
    elseif SB.yielding[statement.name] then
      local sync = SB.sync_lines(ctx, p)
      if #sync > 0 then
        sync[#sync + 1] = line
        for _, l in ipairs(SB.reload_lines(ctx, p)) do sync[#sync + 1] = l end
        lines = sync
      end
    end
    if lines == nil then lines = { line } end
    return emit_util.cache_boundary_lines(ctx, depth, lines, emit_util.cache_call_mode(statement.name))
  end
  if k == 'method' then
    local parts = {}
    local args = statement.args
    for index = 1, #args do
      local form = numeric_method_arg(statement.name, index) and 'num' or nil
      parts[#parts + 1] = emit_expr(args[index], ctx, 0, form)
    end
    local line = p .. method_text(ctx.receiver, statement.name, parts)
    local lines
    if SB.yielding[statement.name] then
      local sync = SB.sync_lines(ctx, p)
      if #sync > 0 then
        sync[#sync + 1] = line
        for _, l in ipairs(SB.reload_lines(ctx, p)) do sync[#sync + 1] = l end
        lines = sync
      end
    end
    if lines == nil then lines = { line } end
    return emit_util.cache_boundary_lines(ctx, depth, lines, emit_util.cache_method_mode(statement.name))
  end
  if k == 'tcall' then
    if statement.name == 'list_delete_all' then
      local lines = emit_util.list_clear_lines((statement.args or {})[1], depth, ctx)
      if lines then return lines end
    end
    local parts = {}
    local args = statement.args
    for i = 1, #args do parts[#parts + 1] = emit_expr(args[i], ctx) end
    if statement.name == 'list_delete_all' then
      return { p .. 'list_delete_all(' .. table.concat(parts, ', ') .. ')' }
    end
    if statement.name == 'insert' and #parts == 2 then
      return { p .. 'if #' .. parts[1] .. ' < 200000 then ' .. parts[1] ..
        '[#' .. parts[1] .. ' + 1] = ' .. parts[2] .. ' end' }
    end
    if list_is_searched(statement.args[1]) then
      if statement.name == 'remove' and #parts == 1 then
        return { p .. 'list_remove(' .. parts[1] .. ', "last")' }
      elseif statement.name == 'remove' and #parts == 2 then
        return { p .. 'list_remove(' .. table.concat(parts, ', ') .. ')' }
      elseif statement.name == 'insert' and #parts == 3 then
        return { p .. 'list_insert(' .. table.concat(parts, ', ') .. ')' }
      end
    end
    return { p .. 'table.' .. statement.name .. '(' .. table.concat(parts, ', ') .. ')' }
  end
  if k == 'setvar' or k == 'changevar' then
    if k == 'setvar' then
      local builder = ctx.builders and ctx.builders[SB.key(statement.owner, statement.name)]
      if builder then
        local rhs = SB.append_rhs(statement.value, statement.owner, statement.name)
        if rhs ~= nil then
          return { p .. builder.local_name .. '[#' .. builder.local_name .. ' + 1] = ' ..
            SB.value_expr(rhs, ctx) }
        end
        if type(statement.value) == 'table' and statement.value.k == 'lit' and
            statement.value.value == '' then
          return { p .. builder.local_name .. ' = {}' }
        end
        return { p .. builder.local_name .. ' = { ' .. emit_expr(statement.value, ctx) .. ' }' }
      end
    end
    local source = statement.value
    if k == 'changevar' then
      source = bin('+', var(statement.owner, statement.name), statement.value)
    end
    local value = emit_expr(source, ctx, 0, k == 'changevar' and 'num' or 'auto')
    local promoted = ctx.promoted and ctx.promoted[SB.key(statement.owner, statement.name)]
    if promoted then
      return emit_locals.write_lines(promoted, statement, source, value, p, ctx, k)
    end
    if statement.owner == "local" and ctx.cached_vars and ctx.cached_vars[statement.name] then
      local entry = ctx.cached_vars[statement.name]
      if entry.written and infer.expr_is_number_value(source, ctx.numeric_locals or {},
          ctx.numeric_globals or {}, CLASS.active_strict, CLASS.global_strict,
          CLASS.active_number, CLASS.global_number) then
        if entry.num_local == entry.raw_local then
          if not CLASS.may_be_nan(source) then
            return { p .. entry.raw_local .. ' = ' .. value }
          end
        else
          local lines = { p .. entry.raw_local .. ' = ' .. value }
          if CLASS.may_be_nan(source) then
            lines[#lines + 1] = p .. entry.num_local .. ' = ' .. entry.raw_local ..
              ' ~= ' .. entry.raw_local .. ' and 0 or ' .. entry.raw_local
          else
            lines[#lines + 1] = p .. entry.num_local .. ' = ' .. entry.raw_local
          end
          return lines
        end
      end
      ctx.cache_invalid = true
    end
    -- A sprite-local variable that only ever holds a number needs no coercion
    -- and no scope lookup, so writing both shadows directly is the same state
    -- change as set_var without the call. The canonical value takes the
    -- expression once and the numeric shadow follows it, and the expression
    -- itself has to be a number: a numeric string would leave the canonical
    -- value a string where set_var would have coerced it. set_var also stores
    -- a NaN as 0 in the numeric shadow, which the guard below reproduces --
    -- Mast 3D's interpolations divide by a zero span and depend on it.
    if statement.owner == "local" and CLASS.active_number[statement.name]
        and infer.expr_is_number_value(source, ctx.numeric_locals or {},
            ctx.numeric_globals or {}, CLASS.active_strict, CLASS.global_strict,
            CLASS.active_number, CLASS.global_number) then
      local shadow = field_access(ctx.receiver .. ".n", statement.name)
      local canonical = field_access(ctx.receiver .. ".vars", statement.name)
      if CLASS.active_no_raw[statement.name] and not CLASS.may_be_nan(source) then
        return { p .. shadow .. " = " .. value }
      end
      -- The value goes through a temporary so the numeric shadow does not
      -- have to hash the name again to read the canonical value back.
      local temp_base = sanitize_identifier(statement.name, 'value')
      if temp_base == 'return_' then
        temp_base = 'result'
      elseif temp_base == 'i' or temp_base == 'j' or temp_base == 'k' then
        temp_base = temp_base .. '_value'
      end
      ctx.used_names = ctx.used_names or {}
      local temp = unique_identifier(temp_base, ctx.used_names)
      local written = { p .. "local " .. temp .. " = " .. value }
      if CLASS.may_be_nan(source) then
        written[#written + 1] = p .. shadow .. " = " .. temp .. " ~= " .. temp .. " and 0 or " .. temp
      else
        written[#written + 1] = p .. shadow .. " = " .. temp
      end
      written[#written + 1] = p .. canonical .. " = " .. temp
      return written
    end
    local target = field_access(var_owner_text(ctx, statement.owner) .. '.vars', statement.name)
    return { p .. target .. ' = ' .. value }
  end
  if k == 'assign' then
    return { p .. emit_expr(statement.target, ctx) .. ' = ' .. emit_expr(statement.value, ctx) }
  end
  if k == 'unsupported' then
    return { p .. '-- unsupported block: ' .. tostring(statement.opcode):gsub('[\r\n]', ' ') }
  end
  if k == 'if' then return emit_if(statement, depth, ctx) end
  if k == 'repeat' then
    local strided = ctx.in_warp and emit_strided.emit(statement, depth, ctx, SB, emit_body); if strided then return strided end
    return SB.emit_loop(statement, depth, ctx, function(c)
      return { p .. 'for _ = 1, ' .. repeat_limit(statement.count, c) .. ' do' }
    end, p .. 'end')
  end
  if k == 'forever' then
    return SB.emit_loop(statement, depth, ctx, function()
      return { p .. 'while true do' }
    end, p .. 'end')
  end
  if k == 'repeat_until' then
    return SB.emit_loop(statement, depth, ctx, function(c)
      return { p .. 'while not (' .. emit_expr(statement.cond, c) .. ') do' }
    end, p .. 'end')
  end
  if k == 'while' then
    return SB.emit_loop(statement, depth, ctx, function(c)
      return { p .. 'while ' .. emit_expr(statement.cond, c) .. ' do' }
    end, p .. 'end')
  end
  if k == 'wait_until' then
    if ctx.cached_vars then ctx.cache_invalid = true end
    local lines = {}
    for _, line in ipairs(SB.sync_lines(ctx, p)) do lines[#lines + 1] = line end
    lines[#lines + 1] = p .. 'while not (' .. emit_expr(statement.cond, ctx) .. ') do'
    lines[#lines + 1] = p .. '  ' .. method_text(ctx.receiver, 'yield', {})
    lines[#lines + 1] = p .. 'end'
    for _, line in ipairs(SB.reload_lines(ctx, p)) do lines[#lines + 1] = line end
    return lines
  end
  if k == 'foreach' then
    if statement.owner == "local" and ctx.cached_vars and ctx.cached_vars[statement.name] then ctx.cache_invalid = true end
    return SB.emit_loop(statement, depth, ctx, function(c)
      local promoted = c.promoted and c.promoted[SB.key(statement.owner, statement.name)]
      if promoted then
        local list_value = statement.list_expr and emit_expr(statement.list_expr, c) or nil
        local count_text = not statement.list_expr and
          foreach_limit(statement.count_expr or lit(0), c) or nil
        local len_text = list_len_text(statement.list_expr, c)
        return emit_locals.foreach_promoted_lines(
          promoted, statement, list_value, count_text, p, len_text)
      end
      local owner = var_owner_text(c, statement.owner)
      local target = p .. '  ' .. field_access(owner .. '.vars', statement.name) .. ' = '
      if statement.list_expr then
        local list_value = emit_expr(statement.list_expr, c)
        local len_value = list_len_text(statement.list_expr, c) or ('#' .. list_value)
        return { p .. 'for i = 1, ' .. len_value .. ' do',
                 target .. list_value .. '[i]' }
      end
      return { p .. 'for i = 1, ' .. foreach_limit(statement.count_expr or lit(0), c) .. ' do',
               target .. 'i' }
    end, p .. 'end')
  end
  if k == 'callproc' then
    local parts = {}
    local callee = ctx.procedures_by_key and ctx.procedures_by_key[statement.key]
    if callee and #(callee.body or {}) == 0 then
      local pure = true
      for _, arg in ipairs(statement.args or {}) do
        if not emit_util.expr_without_random(arg) then pure = false break end
      end
      if pure then return {} end
    end
    for index, arg in ipairs(statement.args) do
      local callee_param = callee and callee.params[index]
      if callee_param and callee_param.numeric and not callee_param.raw_used then
        local ak = type(arg) == 'table' and arg.k or nil
        if ak == 'param' and arg.ref and arg.ref.numeric then
          parts[#parts + 1] = arg.name
        elseif ak == 'coalesce' or ak == 'index' or ak == 'method' or
            (ak == 'call' and arg.name == 'list_item') then
          parts[#parts + 1] = emit_util.numeric_call_arg_text(arg, ctx)
        else
          parts[#parts + 1] = emit_expr(arg, ctx, 0, 'num')
        end
      else
        parts[#parts + 1] = emit_expr(arg, ctx)
      end
    end
    local line = p .. method_text(ctx.receiver, statement.key, parts)
    local sync = SB.sync_lines(ctx, p)
    local lines
    if #sync > 0 then
      sync[#sync + 1] = line
      for _, l in ipairs(SB.reload_lines(ctx, p)) do sync[#sync + 1] = l end
      lines = sync
    else
      lines = { line }
    end
    return emit_util.cache_boundary_lines(ctx, depth, lines, 'flush_reload')
  end
  return { p .. '-- unsupported block: ' .. tostring(k):gsub('[\r\n]', ' ') }
end

emit_stmt = function(statement, depth, ctx) return require("s2l_emit_nan").stmt(statement, depth, ctx, emit_stmt_impl) end
emit_body = function(body, depth, ctx, in_warp)
  return emit_splitter.emit_body(body, depth, ctx, in_warp, emit_stmt, SB.cse_prepare)
end

M.emit_stmt = emit_stmt
M.emit_body = emit_body
M.cse_prepare = SB.cse_prepare

return M
