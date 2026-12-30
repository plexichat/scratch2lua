-- Write collection and numeric/finite/nonzero inference for expressions and
-- call-site arguments.  Procedure-level analyses live in s2l_infer_proc.

local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local S = require("s2l_state")
local emit_util = S.emit_util
local list_is_number = S.list_is_number
local list_is_numeric = S.list_is_numeric
local util = require("s2l_util")
local js_number = util.js_number
local types = require("s2l_types")
local static_type = types.static_type
local of_is_number = types.of_is_number
local NUMERIC_CALLS = types.NUMERIC_CALLS
local NUMERIC_METHODS = types.NUMERIC_METHODS
local ARITH_OPS = { ['+'] = true, ['-'] = true, ['*'] = true, ['/'] = true, ['%'] = true }
local fold = require("s2l_fold")
local fold_expr = fold.fold_expr
local proc = require("s2l_infer_proc")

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
    local args = node.args
    if args then
      for _, arg in ipairs(args) do collect_writes(arg, out, mark_changes) end
    end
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
    local args = node.args
    if args then
      local list_node = args[1]
      if type(list_node) == 'table' and list_node.k == 'list' then
        out[#out + 1] = { list_owner = list_node.owner, list_name = list_node.name,
                          value = args[LIST_WRITERS[node.name]] }
      end
      for _, arg in ipairs(args) do walk_value(arg, out, mark_changes) end
    end
  elseif k == 'tcall' and node.name == 'insert' then
    local args = node.args
    if args then
      local list_node = args[1]
      if type(list_node) == 'table' and list_node.k == 'list' then
        out[#out + 1] = { list_owner = list_node.owner, list_name = list_node.name,
                          value = args[2] }
      end
      for _, arg in ipairs(args) do walk_value(arg, out, mark_changes) end
    end
  elseif k == 'call' or k == 'method' or k == 'tcall' or k == 'callproc' then
    local args = node.args
    if args then
      for _, arg in ipairs(args) do walk_value(arg, out, mark_changes) end
    end
  elseif k == 'assign' then
    walk_value(node.target, out, mark_changes)
    walk_value(node.value, out, mark_changes)
  end
end

local infer = {}

infer.mark_param_uses = proc.mark_param_uses
infer.mark_callproc_param_uses = proc.mark_callproc_param_uses
infer.collect_calls = proc.collect_calls
infer.count_param_coercions = proc.count_param_coercions
infer.YIELDING = proc.YIELDING
infer.body_may_yield = proc.body_may_yield
infer.mark_may_yield = proc.mark_may_yield
infer.mark_effective_warp = proc.mark_effective_warp
infer.UNSAFE_CALLS = proc.UNSAFE_CALLS
infer.DYNAMIC_CALLS = proc.DYNAMIC_CALLS
infer.STOP_CALLS = proc.STOP_CALLS
infer.mark_procedure_facts = proc.mark_procedure_facts
infer.stop_flags = proc.stop_flags

local FOLDABLE = {
  bin = true, un = true, bool = true, call = true, method = true, tcall = true,
  index = true, len = true, table = true,
}
local OPT = S2L_OPT or 3

local function folded(expr)
  if OPT >= 1 and type(expr) == 'table' and FOLDABLE[expr.k] then
    return fold_expr(expr)
  end
  return expr
end
infer.folded = folded

local function literal_is_number(expr)
  local fn = emit_util.literal_number
  if fn ~= nil then return fn(expr) ~= nil end
  return js_number(expr.value) ~= nil
end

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

function infer.init_value_flags(value)
  local kind = type(value)
  if kind == 'boolean' then
    return false, false, true, value, false
  end
  if kind == 'number' then
    local finite = value == value and value ~= math.huge and value ~= -math.huge
    return true, true, finite, finite and value ~= 0, false
  end
  if kind == 'string' then
    local stripped = emit_util.trim(value)
    local number = js_number(value)
    local numeric = stripped ~= '' and js_number(stripped) ~= nil
    local strict = stripped ~= '' and number ~= nil
    local finite
    if number ~= nil then
      finite = number == number and number ~= math.huge and number ~= -math.huge
    else
      finite = stripped ~= 'Infinity' and stripped ~= '+Infinity' and stripped ~= '-Infinity'
    end
    local nonzero = number ~= nil and number == number and number ~= 0 and
      number ~= math.huge and number ~= -math.huge
    return numeric, strict, finite, nonzero, true
  end
  return false, false, false, false, false
end

-- An expression whose emitted value is an actual Lua number.
local function expr_is_number_value(expr, local_num, global_num, local_strict, global_strict,
                                    local_number, global_number)
  if type(expr) ~= 'table' then return false end
  local k = expr.k
  if FOLDABLE[k] and OPT >= 1 then
    expr = fold_expr(expr)
    k = expr.k
  end
  if k == 'var' then
    local known = (expr.owner == 'local') and local_number or global_number
    return known ~= nil and known[expr.name] == true
  end
  if k == 'lit' then return type(expr.value) == 'number' end
  if k == 'bin' then return ARITH_OPS[expr.op] == true end
  if k == 'call' then
    local name = expr.name
    return name == 'num' or NUMERIC_CALLS[name] == true
  end
  if k == 'hex' or k == 'len' then return true end
  if k == 'param' then
    return expr.ref ~= nil and expr.ref.number_value == true
  end
  if k == 'un' then
    return expr.op == '-' and expr_is_number_value(expr.value, local_num, global_num,
      local_strict, global_strict, local_number, global_number)
  end
  if k == 'method' then
    return NUMERIC_METHODS[expr.name] == true or static_type(expr) == 'number'
  end
  if k == 'listr' or k == 'bool' or k == 'tcall' or k == 'coalesce' or
      k == 'index' or k == 'table' or k == 'list' then
    return false
  end
  return static_type(expr) == 'number'
end
infer.expr_is_number_value = expr_is_number_value

-- An expression whose emitted value is numeric-coercible.  `strict` excludes
-- the empty string, which is numeric for a variable's numeric shadow but not
-- for a list item or a raw parameter.
local function expr_is_numeric_value(expr, local_num, global_num, local_strict, global_strict,
                                     strict, local_number, global_number)
  if type(expr) ~= 'table' then return false end
  local k = expr.k
  if FOLDABLE[k] and OPT >= 1 then
    expr = fold_expr(expr)
    k = expr.k
  end
  if k == 'var' then
    local known
    if strict then
      known = (expr.owner == 'local') and local_strict or global_strict
    else
      known = (expr.owner == 'local') and local_num or global_num
    end
    return known ~= nil and known[expr.name] == true
  end
  if k == 'lit' then
    local value = expr.value
    local vt = type(value)
    if vt == 'number' then return true end
    if vt == 'string' then
      if strict then
        return emit_util.trim(value) ~= '' and literal_is_number(expr)
      end
      return literal_is_number(expr)
    end
    return false
  end
  if k == 'bin' then return ARITH_OPS[expr.op] == true end
  if k == 'call' then
    local name = expr.name
    if name == 'num' or NUMERIC_CALLS[name] then return true end
    if name == 'list_item' then
      if not strict and #expr.args >= 1 and type(expr.args[1]) == 'table' and
          expr.args[1].k == 'list' then
        return list_is_numeric(expr.args[1].owner, expr.args[1].name)
      end
    end
    return false
  end
  if k == 'param' then
    if expr.ptype == 'boolean' then return false end
    return expr.ref ~= nil and expr.ref.numeric == true
  end
  if k == 'un' then
    return expr.op == '-' and expr_is_number_value(expr.value, local_num, global_num,
      local_strict, global_strict, local_number, global_number)
  end
  if k == 'len' or k == 'hex' then return true end
  if k == 'listr' then
    local owner, name = expr.list.owner, expr.list.name
    if list_is_number(owner, name) then return true end
    if strict then return false end
    return list_is_numeric(owner, name)
  end
  if k == 'method' then return static_type(expr) == 'number' end
  if k == 'coalesce' then
    return expr_is_numeric_value(expr.left, local_num, global_num, local_strict, global_strict,
             strict, local_number, global_number) and
           expr_is_numeric_value(expr.right, local_num, global_num, local_strict, global_strict,
             strict, local_number, global_number)
  end
  if k == 'index' then
    if not strict and type(expr.base) == 'table' and expr.base.k == 'list' then
      return list_is_numeric(expr.base.owner, expr.base.name)
    end
    return false
  end
  if k == 'prop' then return static_type(expr) == 'number' end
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
  local k = arg.k
  if FOLDABLE[k] and OPT >= 1 then
    arg = fold_expr(arg)
    k = arg.k
  end
  if k == 'lit' then
    if type(arg.value) == 'number' then return true end
    if type(arg.value) == 'string' then
      if not literal_is_number(arg) then return false end
      if param.raw_used then return false end
      if param.compared and emit_util.trim(arg.value) == '' then return false end
      return true
    end
    return false
  end
  if k == 'hex' then return true end
  if k == 'listr' then
    if param.raw_used then return false end
    local owner, name = arg.list.owner, arg.list.name
    if list_is_number(owner, name) then return true end
    if list_is_numeric(owner, name) then
      if emit_util.list_is_finite(owner, name) then return true end
      return (param.base_numeric_uses or param.numeric_uses or 0) > (param.call_count or 0)
    end
    return false
  end
  if k == 'var' then
    if param.raw_used then
      return expr_is_number_value(arg, local_num, global_num, local_strict, global_strict,
                                  local_number, global_number)
    end
    local known = (arg.owner == 'local') and known_locals or known_globals
    return known ~= nil and known[arg.name] == true
  end
  if k == 'param' then
    if arg.ptype == 'boolean' then return false end
    if arg.ref and arg.ref.numeric then return true end
    if arg.ref and arg.ref.number_value then return true end
    if param.raw_used or param.compared then return false end
    if arg.ref and (arg.ref.numeric or arg.ref.hoist_name ~= nil) then return true end
    return (param.numeric_uses or 0) > (param.call_count or 0)
  end
  if k == 'coalesce' or k == 'index' then
    if not param.raw_used and not param.compared and
        (param.numeric_uses or 0) > (param.call_count or 0) then
      return true
    end
    return false
  end
  if k == 'bin' then return ARITH_OPS[arg.op] == true end
  if k == 'len' then return true end
  if k == 'call' then
    local name = arg.name
    if name == 'num' or NUMERIC_CALLS[name] then return true end
    if name == 'list_item' and not param.raw_used and not param.compared and
        (param.numeric_uses or 0) > (param.call_count or 0) then
      return true
    end
    return false
  end
  if k == 'method' then
    local kind = static_type(arg)
    if kind == 'number' then return true end
    if kind ~= nil then return false end
    if arg.name == 'of' and of_is_number(arg) then return true end
    if not param.raw_used and not param.compared and
        (param.numeric_uses or 0) > (param.call_count or 0) then
      return true
    end
    return false
  end
  if k == 'prop' then return static_type(arg) == 'number' end
  return false
end

-- Whether a call site passes an actual Lua number to a numeric parameter.
function infer.arg_is_number_value(arg, param, local_num, global_num, local_strict,
                                   global_strict, local_number, global_number)
  if type(arg) ~= 'table' then return false end
  local k = arg.k
  if FOLDABLE[k] and OPT >= 1 then
    arg = fold_expr(arg)
    k = arg.k
  end
  if k == 'lit' then
    if type(arg.value) == 'number' then return true end
    if type(arg.value) == 'string' then
      if param.raw_used then return false end
      return literal_is_number(arg)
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
    local owner, name = arg.list.owner, arg.list.name
    return list_is_number(owner, name) or list_is_numeric(owner, name)
  end
  if k == 'var' then
    if param.raw_used then
      return expr_is_number_value(arg, local_num, global_num, local_strict,
                                  global_strict, local_number, global_number)
    end
    return true
  end
  if k == 'method' then
    return NUMERIC_METHODS[arg.name] == true or static_type(arg) == 'number' or
      (arg.name == 'of' and of_is_number(arg))
  end
  if k == 'coalesce' or k == 'index' then
    if param.raw_used or param.compared then return false end
    return (param.numeric_uses or 0) > (param.call_count or 0)
  end
  if k == 'call' then
    local name = arg.name
    if name == 'list_item' then
      if param.raw_used or param.compared then return false end
      return (param.numeric_uses or 0) > (param.call_count or 0)
    end
    return name == 'num' or NUMERIC_CALLS[name] == true
  end
  if k == 'bin' then return ARITH_OPS[arg.op] == true end
  if k == 'len' then return true end
  if k == 'prop' then return static_type(arg) == 'number' end
  return false
end


M.infer = infer
M.collect_writes = collect_writes

return M
