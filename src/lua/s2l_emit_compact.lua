-- Scratch list-compaction loop recognition and idiomatic Lua emission.
--
-- A compaction loop reads a list with one index, conditionally copies items
-- to a second index over the same list, and then truncates the tail:
--
--   set write = 1
--   set read = 1
--   repeat length(items):
--     set item = item(read) of items
--     if <condition>:
--       replace item(write) of items with item
--       set write = write + 1
--     change read by 1
--   set i = length(items)
--   repeat ((length(items) - write) + 1):
--     delete (length(items)) of items
--     change i by -1
--
-- The emitter rewrites that sequence to the idiomatic Lua shape:
--
--   local write = 1
--   for read = 1, #items do
--     local item = items[read] or ""
--     if <condition> then
--       items[write] = item
--       write = write + 1
--     end
--   end
--   for i = #items, write, -1 do
--     table.remove(items)
--   end
--
-- The rewrite is only applied when the loop variables and the list are not
-- referenced or written anywhere else in the project, so the local indices
-- and the unguarded list write are provably equivalent to the Scratch blocks.
-- The Scratch variables' final values are written back after the loops.

local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local S = require("s2l_state")
local emit_util = S.emit_util
local helper_defs = require("s2l_helper_defs")
local util = require("s2l_util")
local pad = util.pad
local field_access = util.field_access
local sanitize_identifier = util.sanitize_identifier
local unique_identifier = util.unique_identifier
local method_text = util.method_text
local emit_expr = require("s2l_emit_expr").emit_expr
local emit_cache = require("s2l_emit_cache")
local var_owner_text = emit_cache.var_owner_text
local list_is_string = emit_util.list_is_string
local list_is_non_numeric_string = emit_util.list_is_non_numeric_string

local M = {}

local LIST_WRITE_CALLS = {
  list_set = true, list_replace = true, list_add = true, list_insert = true,
  list_remove = true, list_delete = true, list_delete_all = true,
}
local LIST_WRITE_TCALLS = { insert = true, remove = true, list_delete_all = true }

local PURE_CALLS = {
  eq = true, not_eq = true, neq = true, lt = true, gt = true, le = true, ge = true,
  join = true, length = true, letter_of = true, contains = true,
  list_item = true, list_length = true, list_index_of = true,
  list_contains = true, list_contents = true,
  round = true, mathop = true, mod = true,
  sin = true, cos = true, tan = true, asin = true, acos = true, atan = true,
  abs = true, floor = true, ceiling = true, sqrt = true, ln = true, log = true,
  num = true, to_string = true, bool = true, truthy = true,
  and_ = true, or_ = true, not_ = true,
}

local key_cache = {}
local function var_key(target_name, owner, name)
  if owner == 'global' then return 'global\0' .. name end
  local cache = key_cache[target_name]
  if not cache then cache = {}; key_cache[target_name] = cache end
  local key = cache[name]
  if not key then key = target_name .. '\0local\0' .. name; cache[name] = key end
  return key
end

local list_key = var_key

local function bump(map, key)
  map[key] = (map[key] or 0) + 1
end

local function walk_node(node, target_name, var_counts, list_write_counts)
  if type(node) ~= 'table' then return end
  local k = node.k
  if k == 'var' then
    bump(var_counts, var_key(target_name, node.owner, node.name))
    return
  end
  if k == 'setvar' or k == 'changevar' then
    bump(var_counts, var_key(target_name, node.owner, node.name))
    walk_node(node.value, target_name, var_counts, list_write_counts)
    return
  end
  if k == 'foreach' then
    bump(var_counts, var_key(target_name, node.owner, node.name))
    walk_node(node.list_expr, target_name, var_counts, list_write_counts)
    walk_node(node.count_expr, target_name, var_counts, list_write_counts)
    walk_body(node.body, target_name, var_counts, list_write_counts)
    return
  end
  if k == 'assign' then
    local target = node.target
    if type(target) == 'table' and target.k == 'var' then
      bump(var_counts, var_key(target_name, target.owner, target.name))
    elseif type(target) == 'table' and target.k == 'index' and
        type(target.base) == 'table' and target.base.k == 'list' then
      bump(list_write_counts, list_key(target_name, target.base.owner, target.base.name))
      walk_node(target.index, target_name, var_counts, list_write_counts)
    else
      walk_node(target, target_name, var_counts, list_write_counts)
    end
    walk_node(node.value, target_name, var_counts, list_write_counts)
    return
  end
  if k == 'call' or k == 'tcall' then
    local is_write = (k == 'call' and LIST_WRITE_CALLS[node.name]) or
      (k == 'tcall' and LIST_WRITE_TCALLS[node.name])
    if is_write then
      local first = node.args and node.args[1]
      if type(first) == 'table' and first.k == 'list' then
        bump(list_write_counts, list_key(target_name, first.owner, first.name))
      end
    end
    for _, arg in ipairs(node.args or {}) do
      walk_node(arg, target_name, var_counts, list_write_counts)
    end
    return
  end
  if k == 'if' then
    walk_node(node.cond, target_name, var_counts, list_write_counts)
    walk_body(node.body, target_name, var_counts, list_write_counts)
    walk_body(node.orelse, target_name, var_counts, list_write_counts)
    return
  end
  if k == 'repeat' then
    walk_node(node.count, target_name, var_counts, list_write_counts)
    walk_body(node.body, target_name, var_counts, list_write_counts)
    return
  end
  if k == 'forever' then
    walk_body(node.body, target_name, var_counts, list_write_counts)
    return
  end
  if k == 'repeat_until' or k == 'while' then
    walk_node(node.cond, target_name, var_counts, list_write_counts)
    walk_body(node.body, target_name, var_counts, list_write_counts)
    return
  end
  if k == 'wait_until' then
    walk_node(node.cond, target_name, var_counts, list_write_counts)
    return
  end
  if k == 'callproc' then
    for _, arg in ipairs(node.args or {}) do
      walk_node(arg, target_name, var_counts, list_write_counts)
    end
    return
  end
  if k == 'bin' or k == 'coalesce' then
    walk_node(node.left, target_name, var_counts, list_write_counts)
    walk_node(node.right, target_name, var_counts, list_write_counts)
    return
  end
  if k == 'un' or k == 'bool' or k == 'len' then
    walk_node(node.value, target_name, var_counts, list_write_counts)
    return
  end
  if k == 'index' then
    walk_node(node.base, target_name, var_counts, list_write_counts)
    walk_node(node.index, target_name, var_counts, list_write_counts)
    return
  end
  if k == 'listr' then
    walk_node(node.list, target_name, var_counts, list_write_counts)
    walk_node(node.idx, target_name, var_counts, list_write_counts)
    return
  end
  if k == 'table' then
    for _, item in ipairs(node.items or {}) do
      walk_node(item, target_name, var_counts, list_write_counts)
    end
    return
  end
  if k == 'method' then
    for _, arg in ipairs(node.args or {}) do
      walk_node(arg, target_name, var_counts, list_write_counts)
    end
    return
  end
  if k == 'compact' then
    walk_node(node.cond, target_name, var_counts, list_write_counts)
    return
  end
end

function walk_body(body, target_name, var_counts, list_write_counts)
  for _, stmt in ipairs(body or {}) do
    walk_node(stmt, target_name, var_counts, list_write_counts)
  end
end

local function analyze_project(stage, sprites)
  local var_counts, list_write_counts = {}, {}
  local targets = { stage }
  for _, sprite in ipairs(sprites) do targets[#targets + 1] = sprite end
  for _, target in ipairs(targets) do
    local parser = target.parser
    if parser then
      for _, script in ipairs(parser.scripts or {}) do
        walk_body(script.body, target.name, var_counts, list_write_counts)
      end
      for _, procedure in ipairs(parser.procedures or {}) do
        walk_body(procedure.body, target.name, var_counts, list_write_counts)
      end
    end
  end
  return var_counts, list_write_counts
end

local function is_number_lit(expr, value)
  return type(expr) == 'table' and expr.k == 'lit' and
    type(expr.value) == 'number' and expr.value == value
end

local function is_string_lit(expr, value)
  return type(expr) == 'table' and expr.k == 'lit' and expr.value == value
end

local function is_var(expr, owner, name)
  return type(expr) == 'table' and expr.k == 'var' and
    expr.owner == owner and expr.name == name
end

local function same_var(a, b)
  return a and b and a.owner == b.owner and a.name == b.name
end

local function same_list(a, b)
  return type(a) == 'table' and a.k == 'list' and
    type(b) == 'table' and b.k == 'list' and
    a.owner == b.owner and a.name == b.name
end

local function is_len_of(expr, list)
  if type(expr) ~= 'table' then return false end
  if expr.k == 'len' and same_list(expr.value, list) then return true end
  if expr.k == 'call' and expr.name == 'list_length' and
      #(expr.args or {}) == 1 and same_list(expr.args[1], list) then
    return true
  end
  return false
end

local function match_increment(stmt, var)
  if type(stmt) ~= 'table' then return false end
  if stmt.k == 'changevar' then
    return same_var(stmt, var) and is_number_lit(stmt.value, 1)
  end
  if stmt.k == 'setvar' and same_var(stmt, var) then
    local v = stmt.value
    if type(v) == 'table' and v.k == 'bin' and v.op == '+' then
      if is_var(v.left, var.owner, var.name) and is_number_lit(v.right, 1) then return true end
      if is_var(v.right, var.owner, var.name) and is_number_lit(v.left, 1) then return true end
    end
  end
  return false
end

local function match_decrement(stmt, var)
  if type(stmt) ~= 'table' then return false end
  if stmt.k == 'changevar' then
    return same_var(stmt, var) and is_number_lit(stmt.value, -1)
  end
  if stmt.k == 'setvar' and same_var(stmt, var) then
    local v = stmt.value
    if type(v) == 'table' and v.k == 'bin' then
      if v.op == '+' then
        if is_var(v.left, var.owner, var.name) and is_number_lit(v.right, -1) then return true end
        if is_var(v.right, var.owner, var.name) and is_number_lit(v.left, -1) then return true end
      elseif v.op == '-' then
        if is_var(v.left, var.owner, var.name) and is_number_lit(v.right, 1) then return true end
      end
    end
  end
  return false
end

local function match_list_set(stmt, list, write_var, item_var)
  if type(stmt) ~= 'table' or stmt.k ~= 'call' then return false end
  if stmt.name ~= 'list_set' and stmt.name ~= 'list_replace' then return false end
  local args = stmt.args or {}
  return #args == 3 and same_list(args[1], list) and
    is_var(args[2], write_var.owner, write_var.name) and
    is_var(args[3], item_var.owner, item_var.name)
end

local function match_list_remove_last(stmt, list)
  if type(stmt) ~= 'table' then return false end
  if stmt.k == 'call' and (stmt.name == 'list_remove' or stmt.name == 'list_delete') then
    local args = stmt.args or {}
    if #args == 2 and same_list(args[1], list) then
      return is_len_of(args[2], list) or is_string_lit(args[2], 'last')
    end
  end
  if stmt.k == 'tcall' and stmt.name == 'remove' then
    local args = stmt.args or {}
    return #args == 1 and same_list(args[1], list)
  end
  return false
end

local function unwrap_floor(expr)
  while type(expr) == 'table' and expr.k == 'call' and expr.name == 'mathop' and
      #(expr.args or {}) == 2 and expr.args[1].k == 'lit' and
      type(expr.args[1].value) == 'string' and
      string.lower(string.match(expr.args[1].value, '^%s*(.-)%s*$') or '') == 'floor' do
    expr = expr.args[2]
  end
  return expr
end

local function match_len_minus_write(expr, list, write_var)
  expr = unwrap_floor(expr)
  if type(expr) ~= 'table' or expr.k ~= 'bin' then return false end
  if expr.op == '-' then
    return is_len_of(expr.left, list) and is_var(expr.right, write_var.owner, write_var.name)
  end
  if expr.op == '/' then
    if is_number_lit(expr.right, -1) then
      local inner = unwrap_floor(expr.left)
      if type(inner) == 'table' and inner.k == 'bin' and inner.op == '-' then
        return is_var(inner.left, write_var.owner, write_var.name) and
          is_len_of(inner.right, list)
      end
    end
  end
  return false
end

local function match_truncate_count(expr, list, write_var)
  expr = unwrap_floor(expr)
  if type(expr) ~= 'table' or expr.k ~= 'bin' then return false end
  if expr.op == '+' then
    if is_number_lit(expr.left, 1) and match_len_minus_write(expr.right, list, write_var) then
      return true
    end
    if is_number_lit(expr.right, 1) and match_len_minus_write(expr.left, list, write_var) then
      return true
    end
  elseif expr.op == '-' then
    if is_var(expr.right, write_var.owner, write_var.name) and
        type(expr.left) == 'table' and expr.left.k == 'bin' and expr.left.op == '+' then
      if (is_len_of(expr.left.left, list) and is_number_lit(expr.left.right, 1)) or
          (is_number_lit(expr.left.left, 1) and is_len_of(expr.left.right, list)) then
        return true
      end
    end
    if is_len_of(expr.left, list) and type(expr.right) == 'table' and
        expr.right.k == 'bin' and expr.right.op == '-' and
        is_var(expr.right.left, write_var.owner, write_var.name) and
        is_number_lit(expr.right.right, 1) then
      return true
    end
  end
  return false
end

local function condition_is_pure(expr)
  if type(expr) ~= 'table' then return true end
  local k = expr.k
  if k == 'lit' or k == 'hex' or k == 'var' or k == 'param' or
      k == 'prop' or k == 'list' then
    return true
  end
  if k == 'bin' or k == 'coalesce' then
    return condition_is_pure(expr.left) and condition_is_pure(expr.right)
  end
  if k == 'un' or k == 'bool' or k == 'len' then
    return condition_is_pure(expr.value)
  end
  if k == 'index' then
    return condition_is_pure(expr.base) and condition_is_pure(expr.index)
  end
  if k == 'listr' then
    return condition_is_pure(expr.list) and condition_is_pure(expr.idx)
  end
  if k == 'table' then
    for _, item in ipairs(expr.items or {}) do
      if not condition_is_pure(item) then return false end
    end
    return true
  end
  if k == 'call' then
    if not PURE_CALLS[expr.name] then return false end
    for _, arg in ipairs(expr.args or {}) do
      if not condition_is_pure(arg) then return false end
    end
    return true
  end
  return false
end

local function condition_references_var(expr, owner, name)
  if type(expr) ~= 'table' then return false end
  if expr.k == 'var' and expr.owner == owner and expr.name == name then return true end
  for key, value in pairs(expr) do
    if key ~= 'comments' and key ~= '_range_checked' and key ~= '_range' and
        type(value) == 'table' then
      if condition_references_var(value, owner, name) then return true end
    end
  end
  return false
end

local function match_compaction(body, index)
  local s1 = body[index]
  local s2 = body[index + 1]
  local s3 = body[index + 2]
  if not (s1 and s2 and s3) then return nil end
  if s1.k ~= 'setvar' or not is_number_lit(s1.value, 1) then return nil end
  if s2.k ~= 'setvar' or not is_number_lit(s2.value, 1) then return nil end
  local write_var = { owner = s1.owner, name = s1.name }
  local read_var = { owner = s2.owner, name = s2.name }
  if same_var(write_var, read_var) then return nil end
  if s3.k ~= 'repeat' then return nil end
  local count = unwrap_floor(s3.count)
  local list = nil
  if type(count) == 'table' then
    if count.k == 'len' then
      list = count.value
    elseif count.k == 'call' and count.name == 'list_length' and
        #(count.args or {}) == 1 then
      list = count.args[1]
    end
  end
  if not (type(list) == 'table' and list.k == 'list') then return nil end
  local loop_body = s3.body or {}
  if #loop_body ~= 3 then return nil end
  local item_set = loop_body[1]
  local cond_if = loop_body[2]
  local read_inc = loop_body[3]
  if item_set.k ~= 'setvar' then return nil end
  local item_var = { owner = item_set.owner, name = item_set.name }
  if same_var(item_var, write_var) or same_var(item_var, read_var) then return nil end
  local item_expr = item_set.value
  local item_read = false
  if type(item_expr) == 'table' then
    if item_expr.k == 'listr' and same_list(item_expr.list, list) and
        is_var(item_expr.idx, read_var.owner, read_var.name) then
      item_read = true
    elseif item_expr.k == 'call' and item_expr.name == 'list_item' and
        #(item_expr.args or {}) == 2 and same_list(item_expr.args[1], list) and
        is_var(item_expr.args[2], read_var.owner, read_var.name) then
      item_read = true
    end
  end
  if not item_read then return nil end
  if cond_if.k ~= 'if' then return nil end
  if cond_if.orelse and #cond_if.orelse > 0 then return nil end
  local if_body = cond_if.body or {}
  if #if_body ~= 2 then return nil end
  if not match_list_set(if_body[1], list, write_var, item_var) then return nil end
  if not match_increment(if_body[2], write_var) then return nil end
  if not match_increment(read_inc, read_var) then return nil end
  if not condition_is_pure(cond_if.cond) then return nil end
  if condition_references_var(cond_if.cond, write_var.owner, write_var.name) then return nil end
  if condition_references_var(cond_if.cond, read_var.owner, read_var.name) then return nil end
  local cursor = index + 3
  local i_var = nil
  local s4 = body[cursor]
  if s4 and s4.k == 'setvar' and is_len_of(s4.value, list) then
    i_var = { owner = s4.owner, name = s4.name }
    if same_var(i_var, write_var) or same_var(i_var, read_var) or same_var(i_var, item_var) then
      return nil
    end
    cursor = cursor + 1
  end
  local trunc = body[cursor]
  if not (trunc and trunc.k == 'repeat') then return nil end
  if not match_truncate_count(trunc.count, list, write_var) then return nil end
  local trunc_body = trunc.body or {}
  if i_var then
    if #trunc_body ~= 2 then return nil end
    local remove_first = match_list_remove_last(trunc_body[1], list) and match_decrement(trunc_body[2], i_var)
    local remove_second = match_list_remove_last(trunc_body[2], list) and match_decrement(trunc_body[1], i_var)
    if not (remove_first or remove_second) then return nil end
    if condition_references_var(cond_if.cond, i_var.owner, i_var.name) then return nil end
  else
    if #trunc_body ~= 1 or not match_list_remove_last(trunc_body[1], list) then return nil end
  end
  return {
    list = list,
    write_var = write_var,
    read_var = read_var,
    item_var = item_var,
    i_var = i_var,
    cond = cond_if.cond,
    first = index,
    last = cursor,
  }
end

local function count_inside(body, first, last, target_name)
  local var_counts, list_write_counts = {}, {}
  for idx = first, last do
    walk_node(body[idx], target_name, var_counts, list_write_counts)
  end
  return var_counts, list_write_counts
end

local function can_rewrite(match, body, target_name, total_var_counts, total_list_write_counts)
  local inside_vars, inside_lists = count_inside(body, match.first, match.last, target_name)
  local function var_ok(var)
    local key = var_key(target_name, var.owner, var.name)
    return (inside_vars[key] or 0) == (total_var_counts[key] or 0)
  end
  if not var_ok(match.write_var) then return false end
  if not var_ok(match.read_var) then return false end
  if not var_ok(match.item_var) then return false end
  if match.i_var and not var_ok(match.i_var) then return false end
  local lkey = list_key(target_name, match.list.owner, match.list.name)
  return (inside_lists[lkey] or 0) == (total_list_write_counts[lkey] or 0)
end

local function rewrite_body(body, target_name, total_var_counts, total_list_write_counts, reserved)
  if type(body) ~= 'table' then return end
  local index = 1
  while index <= #body do
    local match = match_compaction(body, index)
    if match and can_rewrite(match, body, target_name, total_var_counts, total_list_write_counts) then
      local node = {
        k = 'compact',
        list = match.list,
        write_var = match.write_var,
        read_var = match.read_var,
        item_var = match.item_var,
        i_var = match.i_var,
        cond = match.cond,
        reserved_names = reserved,
        _range = body[index]._range,
      }
      local comments = {}
      for idx = match.first, match.last do
        local stmt = body[idx]
        if stmt.comments then
          for _, comment in ipairs(stmt.comments) do comments[#comments + 1] = comment end
        end
      end
      if #comments > 0 then node.comments = comments end
      local original_length = #body
      body[index] = node
      for idx = match.first + 1, match.last do body[idx] = nil end
      local write = index + 1
      for idx = match.last + 1, original_length do
        body[write] = body[idx]
        write = write + 1
      end
      for idx = write, original_length do body[idx] = nil end
      index = index + 1
    else
      local stmt = body[index]
      if type(stmt) == 'table' then
        local k = stmt.k
        if k == 'if' then
          rewrite_body(stmt.body, target_name, total_var_counts, total_list_write_counts, reserved)
          rewrite_body(stmt.orelse, target_name, total_var_counts, total_list_write_counts, reserved)
        elseif k == 'repeat' or k == 'forever' or k == 'repeat_until' or
            k == 'while' or k == 'foreach' then
          rewrite_body(stmt.body, target_name, total_var_counts, total_list_write_counts, reserved)
        end
      end
      index = index + 1
    end
  end
end

function M.rewrite_project(stage, sprites)
  local total_var_counts, total_list_write_counts = analyze_project(stage, sprites)
  local targets = { stage }
  for _, sprite in ipairs(sprites) do targets[#targets + 1] = sprite end
  local reserved = {}
  for _, name in ipairs(helper_defs.names or {}) do reserved[name] = true end
  for _, target in ipairs(targets) do
    for _, variable in ipairs(target.variables or {}) do
      reserved[variable.lua_name or variable.name] = true
    end
    for _, list in ipairs(target.lists or {}) do
      reserved[list.lua_name or list.name] = true
    end
  end
  for _, target in ipairs(targets) do
    local parser = target.parser
    if parser then
      for _, script in ipairs(parser.scripts or {}) do
        rewrite_body(script.body, target.name, total_var_counts, total_list_write_counts, reserved)
      end
      for _, procedure in ipairs(parser.procedures or {}) do
        rewrite_body(procedure.body, target.name, total_var_counts, total_list_write_counts, reserved)
      end
    end
  end
end

local function choose_local_name(var, ctx, fallback, allow_i, reserved)
  local base = tostring(var.name or '')
  base = base:gsub('%$%d+$', '')
  if base == '' then base = fallback end
  base = sanitize_identifier(base, fallback)
  ctx.used_names = ctx.used_names or {}
  if allow_i and base == 'i' and
      not (ctx.param_names and ctx.param_names['i']) and
      not (ctx.builder_names and ctx.builder_names['i']) and
      not (ctx.cse_names and ctx.cse_names['i']) and
      not (reserved and reserved['i']) then
    ctx.used_names.i = true
    return 'i'
  end
  local function taken(name)
    if ctx.used_names[name] then return true end
    if ctx.param_names and ctx.param_names[name] then return true end
    if ctx.builder_names and ctx.builder_names[name] then return true end
    if ctx.cse_names and ctx.cse_names[name] then return true end
    if reserved and reserved[name] then return true end
    return false
  end
  if not taken(base) then
    ctx.used_names[base] = true
    return base
  end
  local used = {}
  for name in pairs(ctx.used_names) do used[name] = true end
  if ctx.param_names then
    for name in pairs(ctx.param_names) do used[name] = true end
  end
  if ctx.builder_names then
    for name in pairs(ctx.builder_names) do used[name] = true end
  end
  if ctx.cse_names then
    for name in pairs(ctx.cse_names) do used[name] = true end
  end
  if reserved then
    for name in pairs(reserved) do used[name] = true end
  end
  local name = unique_identifier(base, used)
  ctx.used_names[name] = true
  return name
end

local function substitute_var(node, owner, name, replacement)
  if type(node) ~= 'table' then return node end
  if node.k == 'var' and node.owner == owner and node.name == name then
    return replacement
  end
  local copy = {}
  for key, value in pairs(node) do
    if type(value) == 'table' then
      copy[key] = substitute_var(value, owner, name, replacement)
    else
      copy[key] = value
    end
  end
  return copy
end

local function normalize_condition(expr)
  if type(expr) ~= 'table' then return expr end
  if expr.k == 'un' and expr.op == 'not' then
    local v = expr.value
    if type(v) == 'table' then
      if v.k == 'call' and (v.name == 'eq' or v.name == 'not_eq') and
          #(v.args or {}) == 2 then
        local name = v.name == 'eq' and 'not_eq' or 'eq'
        return { k = 'call', name = name,
          args = { normalize_condition(v.args[1]), normalize_condition(v.args[2]) } }
      end
      if v.k == 'bin' and (v.op == '==' or v.op == '~=') then
        local op = v.op == '==' and '~=' or '=='
        return { k = 'bin', op = op,
          left = normalize_condition(v.left),
          right = normalize_condition(v.right) }
      end
    end
  end
  if expr.k == 'bin' and (expr.op == 'and' or expr.op == 'or') then
    return { k = 'bin', op = expr.op,
      left = normalize_condition(expr.left),
      right = normalize_condition(expr.right) }
  end
  if expr.k == 'call' and (expr.name == 'and_' or expr.name == 'or_') then
    local args = {}
    for i, arg in ipairs(expr.args or {}) do args[i] = normalize_condition(arg) end
    return { k = 'call', name = expr.name, args = args }
  end
  return expr
end

local function condition_item_comparisons_safe(expr, item_var)
  if type(expr) ~= 'table' then return true, false end
  if expr.k == 'un' and expr.op == 'not' then
    return condition_item_comparisons_safe(expr.value, item_var)
  end
  if expr.k == 'bool' then
    return condition_item_comparisons_safe(expr.value, item_var)
  end
  if expr.k == 'bin' and (expr.op == 'and' or expr.op == 'or') then
    local ok1, found1 = condition_item_comparisons_safe(expr.left, item_var)
    local ok2, found2 = condition_item_comparisons_safe(expr.right, item_var)
    return ok1 and ok2, found1 or found2
  end
  if expr.k == 'call' and (expr.name == 'and_' or expr.name == 'or_') then
    local ok, found = true, false
    for _, arg in ipairs(expr.args or {}) do
      local arg_ok, arg_found = condition_item_comparisons_safe(arg, item_var)
      ok = ok and arg_ok
      found = found or arg_found
    end
    return ok, found
  end
  local left, right
  if expr.k == 'call' and (expr.name == 'eq' or expr.name == 'not_eq') and
      #(expr.args or {}) == 2 then
    left, right = expr.args[1], expr.args[2]
  elseif expr.k == 'bin' and (expr.op == '==' or expr.op == '~=') then
    left, right = expr.left, expr.right
  else
    return true, false
  end
  local function is_item(e)
    return type(e) == 'table' and e.k == 'var' and
      e.owner == item_var.owner and e.name == item_var.name
  end
  local function is_nonnum_lit(e)
    return type(e) == 'table' and e.k == 'lit' and type(e.value) == 'string' and
      emit_util.non_numeric_string_literal(e.value)
  end
  if is_item(left) or is_item(right) then
    local other = is_item(left) and right or left
    if is_nonnum_lit(other) then return true, true end
    return false, true
  end
  return true, false
end

local function emit_condition(cond, item_var, list, item_name, ctx)
  local replacement = { k = 'var', owner = 'luavar', name = item_name }
  local string_list = list_is_string(list.owner, list.name)
  local nonnum_list = list_is_non_numeric_string(list.owner, list.name)
  local safe, compares = condition_item_comparisons_safe(cond, item_var)
  local nonnum_literal = safe and compares
  if string_list or nonnum_list or nonnum_literal then
    replacement.string_value = string_list or nonnum_list
    if nonnum_list or nonnum_literal then replacement.nonnum_string = true end
    if string_list or nonnum_list then
      ctx.luavar_strings = ctx.luavar_strings or {}
      ctx.luavar_strings[item_name] = true
    end
  end
  local substituted = substitute_var(cond, item_var.owner, item_var.name, replacement)
  substituted = normalize_condition(substituted)
  local saved_range = ctx.range
  ctx.range = nil
  local text = emit_expr(substituted, ctx)
  ctx.range = saved_range
  return text
end

local function var_target(ctx, var)
  return field_access(var_owner_text(ctx, var.owner) .. '.vars', var.name)
end

function M.emit(node, depth, ctx)
  local p = pad(depth)
  local list = node.list
  local list_text = emit_expr(list, ctx)
  local write_name = choose_local_name(node.write_var, ctx, 'write', false, node.reserved_names)
  local read_name = choose_local_name(node.read_var, ctx, 'read', false, node.reserved_names)
  local item_name = choose_local_name(node.item_var, ctx, 'item', false, node.reserved_names)
  local i_name
  if node.i_var then
    i_name = choose_local_name(node.i_var, ctx, 'i', true, node.reserved_names)
  else
    i_name = choose_local_name({ name = 'i' }, ctx, 'i', true, node.reserved_names)
  end
  local lines = {}
  lines[#lines + 1] = p .. 'local ' .. write_name .. ' = 1'
  lines[#lines + 1] = p .. 'for ' .. read_name .. ' = 1, #' .. list_text .. ' do'
  lines[#lines + 1] = p .. '  local ' .. item_name .. ' = ' ..
    list_text .. '[' .. read_name .. '] or ""'
  local cond_text = emit_condition(node.cond, node.item_var, list, item_name, ctx)
  lines[#lines + 1] = p .. '  if ' .. cond_text .. ' then'
  lines[#lines + 1] = p .. '    ' .. list_text .. '[' .. write_name .. '] = ' .. item_name
  lines[#lines + 1] = p .. '    ' .. write_name .. ' = ' .. write_name .. ' + 1'
  lines[#lines + 1] = p .. '  end'
  if not ctx.in_warp then
    lines[#lines + 1] = p .. '  ' .. method_text(ctx.receiver, 'yield', {})
  end
  lines[#lines + 1] = p .. 'end'
  lines[#lines + 1] = p .. 'if #' .. list_text .. ' > 0 then ' ..
    var_target(ctx, node.item_var) .. ' = ' .. list_text .. '[#' .. list_text .. '] end'
  lines[#lines + 1] = p .. var_target(ctx, node.read_var) .. ' = #' .. list_text .. ' + 1'
  lines[#lines + 1] = p .. 'for ' .. i_name .. ' = #' .. list_text .. ', ' ..
    write_name .. ', -1 do'
  lines[#lines + 1] = p .. '  table.remove(' .. list_text .. ')'
  if not ctx.in_warp then
    lines[#lines + 1] = p .. '  ' .. method_text(ctx.receiver, 'yield', {})
  end
  lines[#lines + 1] = p .. 'end'
  lines[#lines + 1] = p .. var_target(ctx, node.write_var) .. ' = ' .. write_name
  if node.i_var then
    lines[#lines + 1] = p .. var_target(ctx, node.i_var) .. ' = ' .. write_name .. ' - 1'
  end
  return lines
end

return M
