-- Scratch loop count limit emission for repeat and for-each blocks.

local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local S = require("s2l_state")
local emit_util = S.emit_util
local util = require("s2l_util")
local sanitize_identifier = util.sanitize_identifier
local scratch_round = util.scratch_round
local types = require("s2l_types")
local static_type = types.static_type
local emit_cache = require("s2l_emit_cache")
local emit_expr_mod = require("s2l_emit_expr")
local emit_expr = emit_expr_mod.emit_expr
local num_operand_text = emit_expr_mod.num_operand_text
local infer = require("s2l_infer").infer
local fold = require("s2l_fold")
local fold_expr = fold.fold_expr

local M = {}

local LENGTH_MUTATOR_CALLS = {
  list_add = true, list_insert = true, list_delete = true,
  list_remove = true, list_delete_all = true,
}
local LENGTH_MUTATOR_TCALLS = { insert = true, remove = true, list_delete_all = true }
local SAFE_CALL_STATEMENTS = {
  stop_all = true, stop_this_script = true, stop_other_scripts = true,
  unknown_procedure = true,
}

local function mark_list_read(state, node)
  if type(node) ~= 'table' or node.k ~= 'list' then return end
  if node.owner ~= 'local' and node.owner ~= 'global' then return end
  local key = emit_cache.list_key(node.owner, node.name)
  if state.reads[key] == nil then
    state.reads[key] = node
    state.order[#state.order + 1] = node
  end
end

local function mark_list_mutated(state, node)
  if type(node) ~= 'table' or node.k ~= 'list' then return end
  if node.owner ~= 'local' and node.owner ~= 'global' then return end
  state.mutated[emit_cache.list_key(node.owner, node.name)] = true
end

local walk_expr, walk_stmt, walk_body

walk_expr = function(node, state)
  if type(node) ~= 'table' then return end
  local k = node.k
  if k == 'len' then
    mark_list_read(state, node.value)
    walk_expr(node.value, state)
  elseif k == 'bin' or k == 'coalesce' then
    walk_expr(node.left, state)
    walk_expr(node.right, state)
  elseif k == 'un' or k == 'bool' then
    walk_expr(node.value, state)
  elseif k == 'call' then
    if node.name == 'list_length' and (node.args or {})[1] then
      mark_list_read(state, node.args[1])
    end
    for _, arg in ipairs(node.args or {}) do walk_expr(arg, state) end
  elseif k == 'method' then
    for _, arg in ipairs(node.args or {}) do walk_expr(arg, state) end
  elseif k == 'tcall' then
    if LENGTH_MUTATOR_TCALLS[node.name] then
      mark_list_mutated(state, (node.args or {})[1])
    else
      state.blocked = true
    end
    for _, arg in ipairs(node.args or {}) do walk_expr(arg, state) end
  elseif k == 'index' then
    walk_expr(node.base, state)
    walk_expr(node.index, state)
  elseif k == 'listr' then
    walk_expr(node.list, state)
    walk_expr(node.idx, state)
  elseif k == 'table' then
    for _, item in ipairs(node.items or {}) do walk_expr(item, state) end
  elseif k == 'compact' then
    mark_list_read(state, node.list)
    mark_list_mutated(state, node.list)
    walk_expr(node.cond, state)
  end
end

walk_stmt = function(stmt, state)
  if type(stmt) ~= 'table' then return end
  local k = stmt.k
  if k == 'call' then
    local name = stmt.name
    local args = stmt.args or {}
    if name == 'list_set' or name == 'list_replace' then
      mark_list_read(state, args[1])
    elseif LENGTH_MUTATOR_CALLS[name] then
      mark_list_mutated(state, args[1])
    elseif not SAFE_CALL_STATEMENTS[name] then
      state.blocked = true
    end
    for _, arg in ipairs(args) do walk_expr(arg, state) end
  elseif k == 'tcall' then
    local args = stmt.args or {}
    if LENGTH_MUTATOR_TCALLS[stmt.name] then
      mark_list_mutated(state, args[1])
    else
      state.blocked = true
    end
    for _, arg in ipairs(args) do walk_expr(arg, state) end
  elseif k == 'method' then
    if not emit_util.CACHE_SAFE_METHODS[stmt.name] then state.blocked = true end
    for _, arg in ipairs(stmt.args or {}) do walk_expr(arg, state) end
  elseif k == 'callproc' then
    state.blocked = true
    for _, arg in ipairs(stmt.args or {}) do walk_expr(arg, state) end
  elseif k == 'wait_until' then
    state.blocked = true
    walk_expr(stmt.cond, state)
  elseif k == 'setvar' or k == 'changevar' then
    walk_expr(stmt.value, state)
  elseif k == 'assign' then
    walk_expr(stmt.target, state)
    walk_expr(stmt.value, state)
  elseif k == 'if' then
    walk_expr(stmt.cond, state)
    walk_body(stmt.body, state)
    walk_body(stmt.orelse, state)
  elseif k == 'repeat' then
    walk_expr(stmt.count, state)
    walk_body(stmt.body, state)
  elseif k == 'forever' then
    walk_body(stmt.body, state)
  elseif k == 'repeat_until' or k == 'while' then
    walk_expr(stmt.cond, state)
    walk_body(stmt.body, state)
  elseif k == 'foreach' then
    mark_list_read(state, stmt.list_expr)
    walk_expr(stmt.list_expr, state)
    walk_expr(stmt.count_expr, state)
    walk_body(stmt.body, state)
  elseif k == 'compact' then
    mark_list_read(state, stmt.list)
    mark_list_mutated(state, stmt.list)
    walk_expr(stmt.cond, state)
  end
end

walk_body = function(body, state)
  for _, stmt in ipairs(body or {}) do walk_stmt(stmt, state) end
end

function M.list_len_text(node, ctx)
  if type(node) ~= 'table' or node.k ~= 'list' or ctx == nil or ctx.list_len_locals == nil then
    return nil
  end
  return ctx.list_len_locals[emit_cache.list_key(node.owner, node.name)]
end

function M.hoist_list_lengths(statement, ctx, skip_count)
  if not ctx.in_warp then return nil end
  if infer.body_may_yield(statement.body, ctx.procedures_by_key) then return nil end
  local state = { reads = {}, order = {}, mutated = {}, blocked = false }
  walk_body(statement.body, state)
  if not skip_count then
    walk_expr(statement.cond, state)
    walk_expr(statement.count, state)
    walk_expr(statement.count_expr, state)
    mark_list_read(state, statement.list_expr)
    walk_expr(statement.list_expr, state)
  end
  if state.blocked then return nil end
  local existing = ctx.list_len_locals
  local plan = {}
  for _, node in ipairs(state.order) do
    local key = emit_cache.list_key(node.owner, node.name)
    if not state.mutated[key] and not (existing and existing[key]) then
      local base = sanitize_identifier(node.name, 'list') .. '_len'
      local local_name = emit_util.fresh_ctx_name(ctx, base)
      plan[#plan + 1] = {
        key = key, local_name = local_name,
        list_text = emit_cache.list_text(ctx, node.owner, node.name),
      }
    end
  end
  if #plan == 0 then return nil end
  return plan
end

function M.repeat_limit(expr, ctx)
  if ctx.opt >= 1 then expr = fold_expr(expr) end
  if type(expr) == 'table' and expr.k == 'lit' and type(expr.value) ~= 'boolean' then
    if type(expr.value) == 'number' then
      if expr.value == math.floor(expr.value) then return tostring(math.floor(expr.value)) end
      return tostring(scratch_round(expr.value))
    end
  end
  if emit_util.expr_is_integer(expr) then
    return emit_expr(expr, ctx)
  end
  return 'math.floor(' .. num_operand_text(expr, ctx, 0) .. ' + 0.5)'
end

-- scratch-vm's control_for_each counts index = 0, 1, ... while index <
-- Number(VALUE), so a fractional count runs ceil(VALUE) iterations.
function M.foreach_limit(expr, ctx)
  if ctx.opt >= 1 then expr = fold_expr(expr) end
  if type(expr) == 'table' and expr.k == 'lit' and type(expr.value) ~= 'boolean' then
    if type(expr.value) == 'number' then
      return tostring(math.ceil(expr.value))
    end
  end
  if emit_util.expr_is_integer(expr) then
    return emit_expr(expr, ctx)
  end
  if static_type(expr) == 'number' then
    return 'math.ceil(' .. emit_expr(expr, ctx) .. ')'
  end
  return 'math.ceil(to_number(' .. emit_expr(expr, ctx) .. '))'
end

return M
