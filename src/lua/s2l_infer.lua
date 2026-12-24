-- Write collection, numeric/finite/nonzero inference, call/param coercion
-- analysis, effective-warp propagation, and stop flags.

local S = require("s2l_state")
local emit_util = S.emit_util
local list_is_number = S.list_is_number
local list_is_numeric = S.list_is_numeric
local util = require("s2l_util")
local js_number = util.js_number
local numeric_method_arg = util.numeric_method_arg
local types = require("s2l_types")
local static_type = types.static_type
local NUMERIC_METHODS = types.NUMERIC_METHODS
local fold = require("s2l_fold")
local fold_expr = fold.fold_expr

local M = {}

-- -- variable classification (SPEC 3.0.1) ------------------------------------
-- A variable is numeric-known when the project can only ever store numbers
-- into it; a procedure-local set additionally covers variables whose
-- assignments inside one body are all numeric (Scratch reuses names across
-- types, so the enclosing procedure decides).

local STMT_KINDS = {
  call = true, method = true, tcall = true, setvar = true, changevar = true,
  assign = true, ['if'] = true, ['repeat'] = true, forever = true,
  repeat_until = true, ['while'] = true, wait_until = true, foreach = true,
  callproc = true, unsupported = true,
}

local collect_writes  -- forward

-- List writes carry the item that lands in the list, so a list whose every
-- write is numeric holds numbers and its reads need no coercion.
local LIST_WRITERS = { list_add = 2, list_insert = 3, list_set = 3, list_replace = 3 }

local NUMERIC_CALL_ARGS = {
  wait = { [1] = true },
  letter_of = { [1] = true },
  to_number = { [1] = true },
  list_insert = { [2] = true },
  list_set = { [2] = true },
  list_replace = { [2] = true },
  list_remove = { [2] = true },
}

local function numeric_call_arg(name, index)
  local args = NUMERIC_CALL_ARGS[name]
  return args ~= nil and args[index] == true
end

local function walk_value(node, out, mark_changes)
  if type(node) ~= 'table' then return end
  local k = node.k
  if k == 'bin' or k == 'coalesce' then
    collect_writes(node.left, out, mark_changes)
    collect_writes(node.right, out, mark_changes)
  elseif k == 'un' or k == 'bool' or k == 'len' then
    collect_writes(node.value, out, mark_changes)
  elseif k == 'index' then
    collect_writes(node.base, out, mark_changes)
    collect_writes(node.index, out, mark_changes)
  elseif k == 'table' then
    for _, item in ipairs(node.items or {}) do collect_writes(item, out, mark_changes) end
  elseif k == 'call' or k == 'method' or k == 'tcall' then
    for _, arg in ipairs(node.args or {}) do collect_writes(arg, out, mark_changes) end
  elseif STMT_KINDS[k] then
    collect_writes(node, out, mark_changes)
  end
  -- leaves: lit, hex, var, list, prop, param, unsupported
end

collect_writes = function(node, out, mark_changes)
  if type(node) ~= 'table' then return end
  local k = node.k
  if k == 'setvar' then
    out[#out + 1] = { owner = node.owner, name = node.name, value = node.value }
    walk_value(node.value, out, mark_changes)
  elseif k == 'changevar' then
    out[#out + 1] = { owner = node.owner, name = node.name, value = node.value, is_change = true }
    walk_value(node.value, out, mark_changes)
  elseif k == 'foreach' then
    if node.list_expr ~= nil then
      out[#out + 1] = { owner = node.owner, name = node.name, foreach = true,
                        list_expr = node.list_expr }
      walk_value(node.list_expr, out, mark_changes)
    else
      out[#out + 1] = { owner = node.owner, name = node.name, foreach = true, count = true }
      walk_value(node.count_expr, out, mark_changes)
    end
    for _, inner in ipairs(node.body or {}) do collect_writes(inner, out, mark_changes) end
  elseif k == 'if' then
    walk_value(node.cond, out, mark_changes)
    for _, inner in ipairs(node.body or {}) do collect_writes(inner, out, mark_changes) end
    for _, inner in ipairs(node.orelse or {}) do collect_writes(inner, out, mark_changes) end
  elseif k == 'repeat' then
    walk_value(node.count, out, mark_changes)
    for _, inner in ipairs(node.body or {}) do collect_writes(inner, out, mark_changes) end
  elseif k == 'forever' then
    for _, inner in ipairs(node.body or {}) do collect_writes(inner, out, mark_changes) end
  elseif k == 'repeat_until' or k == 'while' then
    walk_value(node.cond, out, mark_changes)
    for _, inner in ipairs(node.body or {}) do collect_writes(inner, out, mark_changes) end
  elseif k == 'wait_until' then
    walk_value(node.cond, out, mark_changes)
  elseif k == 'call' and LIST_WRITERS[node.name] ~= nil then
    local list_node = (node.args or {})[1]
    if type(list_node) == 'table' and list_node.k == 'list' then
      out[#out + 1] = { list_owner = list_node.owner, list_name = list_node.name,
                        value = (node.args or {})[LIST_WRITERS[node.name]] }
    end
    for _, arg in ipairs(node.args or {}) do walk_value(arg, out, mark_changes) end
  elseif k == 'tcall' and node.name == 'insert' then
    local list_node = (node.args or {})[1]
    if type(list_node) == 'table' and list_node.k == 'list' then
      out[#out + 1] = { list_owner = list_node.owner, list_name = list_node.name,
                        value = (node.args or {})[2] }
    end
    for _, arg in ipairs(node.args or {}) do walk_value(arg, out, mark_changes) end
  elseif k == 'call' or k == 'method' or k == 'tcall' or k == 'callproc' then
    for _, arg in ipairs(node.args or {}) do walk_value(arg, out, mark_changes) end
  elseif k == 'assign' then
    walk_value(node.target, out, mark_changes)
    walk_value(node.value, out, mark_changes)
  end
end

local infer = {}

local FOLDABLE = {
  bin = true, un = true, bool = true, call = true, method = true, tcall = true,
  index = true, len = true, table = true,
}

local function folded(expr)
  if S2L_OPT >= 1 and type(expr) == 'table' and FOLDABLE[expr.k] then
    return fold_expr(expr)
  end
  return expr
end
infer.folded = folded

function infer.init_list_item_is_numeric(value)
  if type(value) == 'number' then return true end
  if type(value) == 'string' then
    local stripped = emit_util.trim(value)
    return stripped ~= '' and js_number(stripped) ~= nil
  end
  return false
end

function infer.init_list_item_is_number(value)
  return type(value) == 'number'
end

function infer.init_is_finite_value(value)
  if type(value) == 'boolean' then return true end
  if type(value) == 'number' then
    return value == value and value ~= math.huge and value ~= -math.huge
  end
  if type(value) == 'string' then
    local number = js_number(value)
    if number ~= nil then
      return number == number and number ~= math.huge and number ~= -math.huge
    end
    local stripped = emit_util.trim(value)
    return stripped ~= 'Infinity' and stripped ~= '+Infinity' and stripped ~= '-Infinity'
  end
  return false
end

function infer.init_is_cast_safe_value(value)
  if type(value) == 'boolean' then return false end
  return infer.init_is_finite_value(value)
end

function infer.init_is_nonzero_value(value)
  if type(value) == 'boolean' then return value end
  if type(value) == 'number' then
    return value == value and value ~= 0 and value ~= math.huge and value ~= -math.huge
  end
  if type(value) == 'string' then
    local number = js_number(value)
    return number ~= nil and number == number and number ~= 0 and
      number ~= math.huge and number ~= -math.huge
  end
  return false
end

function infer.init_is_numeric(value)
  if type(value) == 'boolean' then return false end
  if type(value) == 'number' then return true end
  if type(value) == 'string' then
    local stripped = emit_util.trim(value)
    return stripped ~= '' and js_number(stripped) ~= nil
  end
  return false
end

function infer.init_is_strict_numeric(value)
  if type(value) == 'boolean' then return false end
  if type(value) == 'number' then return true end
  if type(value) == 'string' then
    return emit_util.trim(value) ~= '' and js_number(value) ~= nil
  end
  return false
end

-- An expression whose emitted value is an actual Lua number.
local function expr_is_number_value(expr, local_num, global_num, local_strict, global_strict,
                                    local_number, global_number)
  expr = folded(expr)
  if type(expr) ~= 'table' then return false end
  if expr.k == 'var' then
    local known = (expr.owner == 'local') and local_number or global_number
    return known ~= nil and known[expr.name] == true
  end
  if expr.k == 'param' then
    return expr.ref ~= nil and expr.ref.number_value == true
  end
  if expr.k == 'listr' then return false end
  return static_type(expr) == 'number'
end
infer.expr_is_number_value = expr_is_number_value

-- An expression whose emitted value is numeric-coercible.  `strict` excludes
-- the empty string, which is numeric for a variable's numeric shadow but not
-- for a list item or a raw parameter.
local function expr_is_numeric_value(expr, local_num, global_num, local_strict, global_strict,
                                     strict)
  expr = folded(expr)
  if type(expr) ~= 'table' then return false end
  local k = expr.k
  if k == 'lit' then
    local value = expr.value
    if type(value) == 'number' then return true end
    if type(value) == 'string' then
      if strict then
        return emit_util.trim(value) ~= '' and js_number(value) ~= nil
      end
      return js_number(value) ~= nil
    end
    return false
  end
  if k == 'hex' then return true end
  local kind = static_type(expr)
  if kind == 'number' then return true end
  if kind ~= nil then return false end
  if k == 'var' then
    local known
    if strict then
      known = (expr.owner == 'local') and local_strict or global_strict
    else
      known = (expr.owner == 'local') and local_num or global_num
    end
    return known ~= nil and known[expr.name] == true
  end
  if k == 'param' then return expr.ref ~= nil and expr.ref.numeric == true end
  if k == 'method' then return NUMERIC_METHODS[expr.name] or false end
  if k == 'listr' then
    if strict then return false end
    return list_is_numeric(expr.list.owner, expr.list.name)
  end
  if k == 'coalesce' then
    return expr_is_numeric_value(expr.left, local_num, global_num, local_strict, global_strict, strict) and
           expr_is_numeric_value(expr.right, local_num, global_num, local_strict, global_strict, strict)
  end
  if k == 'index' then
    if not strict and type(expr.base) == 'table' and expr.base.k == 'list' then
      return list_is_numeric(expr.base.owner, expr.base.name)
    end
    return false
  end
  if k == 'call' and expr.name == 'list_item' then
    if not strict and #expr.args >= 1 and type(expr.args[1]) == 'table' and expr.args[1].k == 'list' then
      return list_is_numeric(expr.args[1].owner, expr.args[1].name)
    end
    return false
  end
  return false
end
infer.expr_is_numeric_value = expr_is_numeric_value

-- Whether a call site argument can be passed to a numeric parameter as an
-- actual Lua number.  A parameter that is never read raw can receive the
-- numeric form of a variable, numeric string literal or caller parameter;
-- a raw-read parameter must already receive a number-valued expression.
function infer.arg_can_be_number(arg, param, local_num, global_num, local_strict, global_strict,
                                 local_number, global_number, known_locals, known_globals)
  if type(arg) ~= 'table' then return false end
  arg = folded(arg)
  if arg == nil then return false end
  if arg.k == 'lit' then
    if type(arg.value) == 'number' then return true end
    if type(arg.value) == 'string' then
      if js_number(arg.value) == nil then return false end
      if param.raw_used then return false end
      if param.compared and emit_util.trim(arg.value) == '' then return false end
      return true
    end
    return false
  end
  if arg.k == 'hex' then return true end
  if arg.k == 'listr' and param.raw_used then return false end
  local kind = static_type(arg)
  if kind == 'number' then return true end
  if kind ~= nil then return false end
  if arg.k == 'var' then
    if param.raw_used then
      return expr_is_number_value(arg, local_num, global_num, local_strict, global_strict,
                                  local_number, global_number)
    end
    local known = (arg.owner == 'local') and known_locals or known_globals
    return known ~= nil and known[arg.name] == true
  end
  if arg.k == 'param' then
    if arg.ref and arg.ref.number_value then return true end
    if param.raw_used or param.compared then return false end
    if arg.ref and (arg.ref.numeric or arg.ref.hoist_name ~= nil) then return true end
    return (param.numeric_uses or 0) > (param.call_count or 0)
  end
  if arg.k == 'listr' then
    if param.raw_used then return false end
    if list_is_number(arg.list.owner, arg.list.name) then return true end
    if list_is_numeric(arg.list.owner, arg.list.name) then return true end
    return false
  end
  if not param.raw_used and not param.compared and
      (param.numeric_uses or 0) > (param.call_count or 0) then
    if arg.k == 'coalesce' or arg.k == 'index' or arg.k == 'method' or
        (arg.k == 'call' and arg.name == 'list_item') then
      return true
    end
  end
  return false
end

-- Whether a call site passes an actual Lua number to a numeric parameter.
function infer.arg_is_number_value(arg, param, local_num, global_num, local_strict,
                                   global_strict, local_number, global_number)
  if type(arg) ~= 'table' then return false end
  arg = folded(arg)
  if arg == nil then return false end
  local k = arg.k
  if k == 'lit' then
    if type(arg.value) == 'number' then return true end
    if type(arg.value) == 'string' then
      if param.raw_used then return false end
      return js_number(arg.value) ~= nil
    end
    return false
  end
  if k == 'hex' then return true end
  if k == 'param' then
    if param.raw_used then return arg.ref ~= nil and arg.ref.number_value == true end
    if arg.ref == nil then return true end
    if not arg.ref.numeric then return true end
    return arg.ref.number_value == true
  end
  if k == 'listr' then
    if param.raw_used then return false end
    return list_is_number(arg.list.owner, arg.list.name) or
      list_is_numeric(arg.list.owner, arg.list.name)
  end
  if k == 'var' then
    if param.raw_used then
      return expr_is_number_value(arg, local_num, global_num, local_strict,
                                  global_strict, local_number, global_number)
    end
    return true
  end
  if k == 'method' then
    return NUMERIC_METHODS[arg.name] or static_type(arg) == 'number'
  end
  if k == 'coalesce' or k == 'index' or (k == 'call' and arg.name == 'list_item') then
    if param.raw_used or param.compared then return false end
    return (param.numeric_uses or 0) > (param.call_count or 0)
  end
  return static_type(arg) == 'number'
end

-- Mark how each parameter is read: raw reads observe the exact value, numeric
-- reads coerce it, and comparisons need a real number to stay native.
function infer.mark_param_uses(procedure)
  local function mark(expr, numeric, compared)
    if type(expr) ~= 'table' then return end
    local k = expr.k
    if k == 'param' then
      local ref = expr.ref
      if ref then
        if numeric then
          ref.numeric_uses = (ref.numeric_uses or 0) + 1
          if compared then ref.compared = true end
        else
          ref.raw_used = true
        end
      end
      return
    end
    if k == 'bin' then
      local op = expr.op
      if op == '+' or op == '-' or op == '*' or op == '/' or op == '%' then
        mark(expr.left, true, compared)
        mark(expr.right, true, compared)
      elseif op == '==' or op == '~=' or op == '<' or op == '>' or op == '<=' or op == '>=' then
        mark(expr.left, true, true)
        mark(expr.right, true, true)
      else
        mark(expr.left, false, false)
        mark(expr.right, false, false)
      end
      return
    end
    if k == 'un' or k == 'bool' or k == 'len' then
      mark(expr.value, false, false)
      return
    end
    if k == 'coalesce' then
      mark(expr.left, false, false)
      mark(expr.right, false, false)
      return
    end
    if k == 'index' then
      mark(expr.base, false, false)
      mark(expr.index, false, false)
      return
    end
    if k == 'listr' then
      mark(expr.idx, false, false)
      return
    end
    if k == 'table' then
      for _, item in ipairs(expr.items or {}) do mark(item, false, false) end
      return
    end
    if k == 'call' then
      local name = expr.name
      local args = expr.args or {}
      if name == 'add' or name == 'sub' or name == 'mul' or name == 'div' or name == 'mod' then
        for _, arg in ipairs(args) do mark(arg, true, compared) end
      elseif name == 'eq' or name == 'not_eq' or name == 'lt' or name == 'gt' or
          name == 'le' or name == 'ge' then
        for _, arg in ipairs(args) do mark(arg, true, true) end
      elseif name == 'round' then
        for _, arg in ipairs(args) do mark(arg, true, compared) end
      elseif name == 'mathop' then
        if args[1] then mark(args[1], false, false) end
        if args[2] then mark(args[2], true, compared) end
      elseif name == 'random' then
        for _, arg in ipairs(args) do mark(arg, true, compared) end
      elseif name == 'list_item' then
        if args[1] then mark(args[1], false, false) end
        if args[2] then mark(args[2], true, compared) end
      else
        for index, arg in ipairs(args) do
          mark(arg, numeric_call_arg(name, index), false)
        end
      end
      return
    end
    if k == 'method' then
      for index, arg in ipairs(expr.args or {}) do
        mark(arg, numeric_method_arg(expr.name, index), false)
      end
      return
    end
    if k == 'tcall' then
      for _, arg in ipairs(expr.args or {}) do mark(arg, false, false) end
      return
    end
  end
  local function walk_stmt(stmt)
    if type(stmt) ~= 'table' then return end
    local k = stmt.k
    if k == 'setvar' then
      mark(stmt.value, false, false)
    elseif k == 'changevar' then
      mark(stmt.value, true, false)
    elseif k == 'assign' then
      mark(stmt.target, false, false)
      mark(stmt.value, false, false)
    elseif k == 'if' then
      mark(stmt.cond, false, false)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
      for _, inner in ipairs(stmt.orelse or {}) do walk_stmt(inner) end
    elseif k == 'repeat' then
      mark(stmt.count, true, false)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
    elseif k == 'forever' then
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
    elseif k == 'repeat_until' or k == 'while' then
      mark(stmt.cond, false, false)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
    elseif k == 'wait_until' then
      mark(stmt.cond, false, false)
    elseif k == 'foreach' then
      mark(stmt.list_expr, false, false)
      mark(stmt.count_expr, true, false)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
    elseif k == 'call' then
      for index, arg in ipairs(stmt.args or {}) do
        mark(arg, numeric_call_arg(stmt.name, index), false)
      end
    elseif k == 'method' then
      for index, arg in ipairs(stmt.args or {}) do
        mark(arg, numeric_method_arg(stmt.name, index), false)
      end
    elseif k == 'tcall' or k == 'callproc' then
      for _, arg in ipairs(stmt.args or {}) do mark(arg, false, false) end
    end
  end
  for _, statement in ipairs(procedure.body or {}) do walk_stmt(statement) end
end

local collect_calls
local function collect_calls_in_list(list, out)
  for _, inner in ipairs(list or {}) do
    local k = inner.k
    if k == 'callproc' then
      out[#out + 1] = inner
    elseif k == 'if' or k == 'repeat' or k == 'forever' or k == 'repeat_until' or
        k == 'while' or k == 'foreach' then
      collect_calls(inner, out)
    end
  end
end
collect_calls = function(node, out)
  if type(node) ~= 'table' then return end
  local k = node.k
  if k == 'callproc' then
    out[#out + 1] = node
  elseif k == 'if' then
    collect_calls_in_list(node.body, out)
    collect_calls_in_list(node.orelse, out)
  elseif k == 'repeat' or k == 'forever' or k == 'repeat_until' or k == 'while' or k == 'foreach' then
    collect_calls_in_list(node.body, out)
  end
end
infer.collect_calls = collect_calls

-- Count the scratch.num(param) calls a procedure body will emit, so a
-- parameter read numerically more than once can be coerced once at entry.
function infer.count_param_coercions(procedure, procs_by_key)
  local counts = {}
  local function count(ref)
    if ref then counts[ref] = (counts[ref] or 0) + 1 end
  end
  local function walk_expr(expr, numeric)
    if type(expr) ~= 'table' then return end
    local k = expr.k
    if k == 'param' then
      if numeric and expr.ref and (not expr.ref.numeric or not expr.ref.nan_free) then
        count(expr.ref)
      end
      return
    end
    if k == 'bin' then
      local op = expr.op
      if op == '+' or op == '-' or op == '*' or op == '/' or op == '%' then
        walk_expr(expr.left, true)
        walk_expr(expr.right, true)
      elseif op == '==' or op == '~=' or op == '<' or op == '>' or op == '<=' or op == '>=' then
        local function cmp_operand(operand)
          if type(operand) == 'table' and operand.k == 'param' and operand.ref and
              operand.ref.numeric and not operand.ref.nan_free then
            count(operand.ref)
          else
            walk_expr(operand, false)
          end
        end
        cmp_operand(expr.left)
        cmp_operand(expr.right)
      else
        walk_expr(expr.left, false)
        walk_expr(expr.right, false)
      end
      return
    end
    if k == 'call' then
      local args = expr.args or {}
      local name = expr.name
      if name == 'mathop' and args[1] and args[1].k == 'lit' and
          type(args[1].value) == 'string' then
        local op = string.lower(string.match(args[1].value, '^%s*(.-)%s*$') or args[1].value)
        local fold = (op == 'abs' or op == 'floor' or op == 'ceiling' or op == 'sqrt' or
                      op == 'ln' or op == 'log' or op == 'e ^' or op == '10 ^')
        walk_expr(args[1], false)
        if args[2] then walk_expr(args[2], fold) end
      elseif name == 'add' or name == 'sub' or name == 'mul' or name == 'div' or
          name == 'mod' or name == 'round' or name == 'random' then
        for _, arg in ipairs(args) do walk_expr(arg, true) end
      elseif name == 'eq' or name == 'not_eq' or name == 'lt' or name == 'gt' or
          name == 'le' or name == 'ge' then
        for _, arg in ipairs(args) do
          if type(arg) == 'table' and arg.k == 'param' and arg.ref and
              arg.ref.numeric and not arg.ref.nan_free then
            count(arg.ref)
          else
            walk_expr(arg, false)
          end
        end
      elseif name == 'list_item' then
        if args[1] then walk_expr(args[1], false) end
        if args[2] then walk_expr(args[2], true) end
      else
        for index, arg in ipairs(args) do
          walk_expr(arg, numeric_call_arg(name, index))
        end
      end
      return
    end
    if k == 'method' then
      for index, arg in ipairs(expr.args or {}) do
        walk_expr(arg, numeric_method_arg(expr.name, index))
      end
      return
    end
    if k == 'tcall' then
      for _, arg in ipairs(expr.args or {}) do walk_expr(arg, false) end
      return
    end
    if k == 'coalesce' then
      walk_expr(expr.left, false)
      walk_expr(expr.right, false)
      return
    end
    if k == 'index' then
      walk_expr(expr.base, false)
      walk_expr(expr.index, false)
      return
    end
    if k == 'listr' then
      walk_expr(expr.idx, false)
      return
    end
    if k == 'len' or k == 'un' or k == 'bool' then
      walk_expr(expr.value, false)
      return
    end
    if k == 'table' then
      for _, item in ipairs(expr.items or {}) do walk_expr(item, false) end
      return
    end
  end
  local function walk_stmt(stmt)
    if type(stmt) ~= 'table' then return end
    local k = stmt.k
    if k == 'setvar' then
      walk_expr(stmt.value, false)
    elseif k == 'changevar' then
      walk_expr(stmt.value, true)
    elseif k == 'assign' then
      walk_expr(stmt.target, false)
      walk_expr(stmt.value, false)
    elseif k == 'if' then
      walk_expr(stmt.cond, false)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
      for _, inner in ipairs(stmt.orelse or {}) do walk_stmt(inner) end
    elseif k == 'repeat' then
      walk_expr(stmt.count, true)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
    elseif k == 'forever' then
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
    elseif k == 'repeat_until' or k == 'while' then
      walk_expr(stmt.cond, false)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
    elseif k == 'wait_until' then
      walk_expr(stmt.cond, false)
    elseif k == 'foreach' then
      walk_expr(stmt.list_expr, false)
      walk_expr(stmt.count_expr, true)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
    elseif k == 'call' then
      for index, arg in ipairs(stmt.args or {}) do
        walk_expr(arg, numeric_call_arg(stmt.name, index))
      end
    elseif k == 'method' then
      for index, arg in ipairs(stmt.args or {}) do
        walk_expr(arg, numeric_method_arg(stmt.name, index))
      end
    elseif k == 'tcall' then
      for _, arg in ipairs(stmt.args or {}) do walk_expr(arg, false) end
    elseif k == 'callproc' then
      local callee = procs_by_key and procs_by_key[stmt.key]
      for index, arg in ipairs(stmt.args or {}) do
        local callee_param = callee and callee.params[index]
        if callee_param and callee_param.numeric and not callee_param.raw_used then
          if type(arg) == 'table' and arg.k == 'param' then
            if not (arg.ref and arg.ref.numeric) then count(arg.ref) end
          else
            walk_expr(arg, false)
          end
        else
          walk_expr(arg, false)
        end
      end
    end
  end
  for _, statement in ipairs(procedure.body or {}) do walk_stmt(statement) end
  for _, param in ipairs(procedure.params) do
    param.coerce_uses = counts[param] or 0
  end
end

infer.YIELDING = {
  wait = true, wait_until = true, broadcast_and_wait = true, ask_and_wait = true,
  glide_to = true, glide_to_xy = true, say_for = true, think_for = true,
  play_sound_until_done = true,
}

local YIELDING = infer.YIELDING

-- Whether a body can yield a frame while running in warp context: explicit
-- waiting blocks always yield, and a custom-block call yields only when the
-- callee can yield. Loops inside a callee do not yield in warp context.
function infer.body_may_yield(body, procedures_by_key)
  for _, statement in ipairs(body or {}) do
    local k = statement.k
    if k == 'call' or k == 'method' or k == 'tcall' then
      if YIELDING[statement.name] then return true end
    elseif k == 'wait_until' then
      return true
    elseif k == 'callproc' then
      local callee = procedures_by_key and procedures_by_key[statement.key]
      if callee == nil or callee.may_yield ~= false then return true end
    elseif k == 'if' then
      if infer.body_may_yield(statement.body, procedures_by_key) or
          infer.body_may_yield(statement.orelse, procedures_by_key) then
        return true
      end
    elseif k == 'repeat' or k == 'forever' or k == 'repeat_until' or
        k == 'while' or k == 'foreach' then
      if infer.body_may_yield(statement.body, procedures_by_key) then return true end
    end
  end
  return false
end

-- Propagate whether each procedure can yield through the call graph, so a
-- warp loop that only calls non-yielding procedures can omit its dead
-- warp_tick guard.
function infer.mark_may_yield(procedures)
  local by_key = {}
  for _, procedure in ipairs(procedures or {}) do
    by_key[procedure.key] = procedure
    procedure.may_yield = false
  end
  local changed = true
  while changed do
    changed = false
    for _, procedure in ipairs(procedures or {}) do
      if not procedure.may_yield and infer.body_may_yield(procedure.body, by_key) then
        procedure.may_yield = true
        changed = true
      end
    end
  end
end

-- A non-warp procedure reached only from warp procedures runs without screen
-- refresh in every call, so its loops never yield either.
function infer.mark_effective_warp(procedures, scripts)
  local callers = {}
  for _, procedure in ipairs(procedures or {}) do
    callers[procedure.key] = {}
    procedure.effective_warp = false
  end
  local function record(caller_key, body)
    for _, statement in ipairs(body or {}) do
      local calls = {}
      infer.collect_calls(statement, calls)
      for _, call in ipairs(calls) do
        local list = callers[call.key]
        if list then list[#list + 1] = caller_key end
      end
    end
  end
  for _, procedure in ipairs(procedures or {}) do record(procedure.key, procedure.body) end
  for _, script in ipairs(scripts or {}) do record(nil, script.body) end
  local effective, candidate = {}, {}
  for _, procedure in ipairs(procedures or {}) do
    local key = procedure.key
    if procedure.warp then
      effective[key] = true
    elseif #callers[key] > 0 then
      candidate[key] = true
    end
  end
  local changed = true
  while changed do
    changed = false
    for key in pairs(candidate) do
      if not effective[key] then
        local ok = true
        for _, caller in ipairs(callers[key]) do
          if caller == nil or not (effective[caller] or candidate[caller]) then
            ok = false
            break
          end
        end
        if ok then
          effective[key] = true
          changed = true
        end
      end
    end
  end
  for _, procedure in ipairs(procedures or {}) do
    procedure.effective_warp = effective[procedure.key] or false
  end
end

-- Per-procedure facts for loop-local promotion and stop-flag emission:
-- whether a procedure can yield, stop the thread or read variables
-- dynamically, and which variables it touches, propagated through the call
-- graph.
infer.UNSAFE_CALLS = {
  wait = true, wait_until = true, broadcast_and_wait = true, ask_and_wait = true,
  glide_to = true, glide_to_xy = true, say_for = true, think_for = true,
  play_sound_until_done = true,
  stop_this_script = true, stop_all = true,
  broadcast = true, create_clone = true, create_clone_of = true, delete_clone = true,
  of = true, get_var = true, set_var = true, get = true, change = true,
  show_variable = true, hide_variable = true,
  unknown_procedure = true,
}
infer.DYNAMIC_CALLS = {
  of = true, get_var = true, set_var = true, get = true, change = true,
  show_variable = true, hide_variable = true,
}
-- stop_this_script is lowered to `return` inside procedures, so only stop_all
-- can unwind a procedure body with a sentinel.
infer.STOP_CALLS = { stop_all = true }

function infer.mark_procedure_facts(procedures)
  local facts = {}
  local function key_of(owner, name) return owner .. '\0' .. name end
  local function owner_ok(owner) return owner == 'local' or owner == 'global' end
  for _, procedure in ipairs(procedures or {}) do
    facts[procedure.key] = { vars = {}, callees = {}, unsafe = false,
                             touches_all = false, stops = false }
  end
  local function walk_expr(expr, fact)
    if type(expr) ~= 'table' then return end
    local k = expr.k
    if k == 'var' then
      if owner_ok(expr.owner) then fact.vars[key_of(expr.owner, expr.name)] = true end
    elseif k == 'bin' or k == 'coalesce' then
      walk_expr(expr.left, fact)
      walk_expr(expr.right, fact)
    elseif k == 'un' or k == 'bool' or k == 'len' then
      walk_expr(expr.value, fact)
    elseif k == 'call' or k == 'method' or k == 'tcall' then
      local name = expr.name
      if infer.UNSAFE_CALLS[name] then fact.unsafe = true end
      if infer.DYNAMIC_CALLS[name] then fact.touches_all = true end
      if infer.STOP_CALLS[name] then fact.stops = true end
      for _, arg in ipairs(expr.args or {}) do walk_expr(arg, fact) end
    elseif k == 'index' then
      walk_expr(expr.base, fact)
      walk_expr(expr.index, fact)
    elseif k == 'listr' then
      walk_expr(expr.list, fact)
      walk_expr(expr.idx, fact)
    elseif k == 'table' then
      for _, item in ipairs(expr.items or {}) do walk_expr(item, fact) end
    end
  end
  local function walk_stmt(stmt, fact)
    if type(stmt) ~= 'table' then return end
    local k = stmt.k
    if k == 'setvar' or k == 'changevar' then
      if owner_ok(stmt.owner) then fact.vars[key_of(stmt.owner, stmt.name)] = true end
      walk_expr(stmt.value, fact)
    elseif k == 'if' then
      walk_expr(stmt.cond, fact)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner, fact) end
      for _, inner in ipairs(stmt.orelse or {}) do walk_stmt(inner, fact) end
    elseif k == 'repeat' then
      walk_expr(stmt.count, fact)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner, fact) end
    elseif k == 'forever' then
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner, fact) end
    elseif k == 'repeat_until' or k == 'while' then
      walk_expr(stmt.cond, fact)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner, fact) end
    elseif k == 'wait_until' then
      fact.unsafe = true
      walk_expr(stmt.cond, fact)
    elseif k == 'foreach' then
      if owner_ok(stmt.owner) then fact.vars[key_of(stmt.owner, stmt.name)] = true end
      walk_expr(stmt.list_expr, fact)
      walk_expr(stmt.count_expr, fact)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner, fact) end
    elseif k == 'callproc' then
      if type(stmt.key) == 'string' then fact.callees[stmt.key] = true end
      for _, arg in ipairs(stmt.args or {}) do walk_expr(arg, fact) end
    elseif k == 'call' or k == 'method' then
      local name = stmt.name
      if infer.UNSAFE_CALLS[name] then fact.unsafe = true end
      if infer.DYNAMIC_CALLS[name] then fact.touches_all = true end
      if infer.STOP_CALLS[name] then fact.stops = true end
      for _, arg in ipairs(stmt.args or {}) do walk_expr(arg, fact) end
    elseif k == 'tcall' then
      for _, arg in ipairs(stmt.args or {}) do walk_expr(arg, fact) end
    elseif k == 'assign' then
      if type(stmt.target) == 'table' and stmt.target.k == 'var' then
        if owner_ok(stmt.target.owner) then
          fact.vars[key_of(stmt.target.owner, stmt.target.name)] = true
        end
        fact.unsafe = true
      end
      walk_expr(stmt.target, fact)
      walk_expr(stmt.value, fact)
    elseif k == 'compact' then
      fact.unsafe = true
      walk_expr(stmt.cond, fact)
      for _, field in ipairs({ 'write_var', 'read_var', 'item_var', 'i_var' }) do
        local v = stmt[field]
        if type(v) == 'table' and owner_ok(v.owner) then
          fact.vars[key_of(v.owner, v.name)] = true
        end
      end
    elseif k == 'unsupported' then
      fact.unsafe = true
    end
  end
  for _, procedure in ipairs(procedures or {}) do
    local fact = facts[procedure.key]
    for _, stmt in ipairs(procedure.body or {}) do walk_stmt(stmt, fact) end
  end
  local changed = true
  while changed do
    changed = false
    for _, procedure in ipairs(procedures or {}) do
      local fact = facts[procedure.key]
      for callee_key in pairs(fact.callees) do
        local callee = facts[callee_key]
        if callee == nil then
          if not fact.unsafe then fact.unsafe = true; changed = true end
          if not fact.touches_all then fact.touches_all = true; changed = true end
        else
          if callee.unsafe and not fact.unsafe then fact.unsafe = true; changed = true end
          if callee.touches_all and not fact.touches_all then
            fact.touches_all = true; changed = true
          end
          if callee.stops and not fact.stops then fact.stops = true; changed = true end
          for var_key in pairs(callee.vars) do
            if not fact.vars[var_key] then fact.vars[var_key] = true; changed = true end
          end
        end
      end
    end
  end
  for _, procedure in ipairs(procedures or {}) do
    local fact = facts[procedure.key]
    procedure.promotion_unsafe = fact.unsafe
    procedure.touches_all = fact.touches_all
    procedure.touched_vars = fact.vars
    procedure.stops = fact.stops
  end
  return facts
end

infer.stop_flags = function(procedures)
  local need = false
  for _, procedure in ipairs(procedures or {}) do
    if procedure.stops == nil then need = true break end
  end
  if need then infer.mark_procedure_facts(procedures) end
  local stops = {}
  for _, procedure in ipairs(procedures or {}) do
    stops[procedure.key] = procedure.stops == true
  end
  return stops
end

M.infer = infer
M.collect_writes = collect_writes

return M
