-- Expression emission, numeric/string operand text, comparisons, mathops,
-- finiteness/nonzero/cast-safety predicates, repeatability, and expression CSE
-- keys.

local S = require("s2l_state")
local emit_util = S.emit_util
local list_is_number = S.list_is_number
local list_is_numeric = S.list_is_numeric
local util = require("s2l_util")
local field_access = util.field_access
local js_number = util.js_number
local lua_string = util.lua_string
local lua_value = util.lua_value
local method_text = util.method_text
local numeric_method_arg = util.numeric_method_arg
local types = require("s2l_types")
local static_type = types.static_type
local cmp_class = types.cmp_class
local constant_number = types.constant_number
local num_form_is_number = types.num_form_is_number
local NUMERIC_CALLS = types.NUMERIC_CALLS
local BOOLEAN_CALLS = types.BOOLEAN_CALLS
local NUMERIC_METHODS = types.NUMERIC_METHODS
local emit_cache = require("s2l_emit_cache")
local var_text = emit_cache.var_text
local var_num_text = emit_cache.var_num_text
local var_str_text = emit_cache.var_str_text
local list_text = emit_cache.list_text
local fold = require("s2l_fold")
local fold_expr = fold.fold_expr
local range_facts = require("s2l_range_facts")

local M = {}

local ARITHMETIC_HELPERS = { ['+'] = 'add', ['-'] = 'sub', ['*'] = 'mul', ['/'] = 'div', ['%'] = 'mod' }
local COMPARISON_HELPERS = { ['=='] = 'eq', ['~='] = 'neq', ['<'] = 'lt', ['>'] = 'gt', ['<='] = 'le', ['>='] = 'ge' }
local BINARY_PRECEDENCE = {
  ['or'] = 1, ['and'] = 2, ['=='] = 3, ['~='] = 3, ['<'] = 3, ['>'] = 3,
  ['<='] = 3, ['>='] = 3, ['..'] = 4, ['+'] = 5, ['-'] = 5, ['*'] = 6,
  ['/'] = 6, ['%'] = 6,
}
local RIGHT_ASSOCIATIVE = { ['..'] = true }
local NON_ASSOCIATIVE_RIGHT = { ['-'] = true, ['/'] = true, ['%'] = true }

local COMPARISON_CALL_OPS = { eq = '==', not_eq = '~=', lt = '<', gt = '>', le = '<=', ge = '>=' }

local HELPER_CALLS = {
  join = 'join', letter_of = 'letter_of', length = 'length', contains = 'contains',
  list_index_of = 'list_index_of', list_item = 'list_item',
  list_contains = 'list_contains', list_contents = 'list_contents',
  list_add = 'list_add', list_delete = 'list_delete', list_insert = 'list_insert',
  list_remove = 'list_remove', list_set = 'list_set', list_delete_all = 'list_delete_all',
}

local RECEIVER_METHODS = {
  random = true, answer = true, key_pressed = true, mouse_down = true,
  mouse_x = true, mouse_y = true, loudness = true, timer = true,
  current = true, days_since_2000 = true, username = true,
}

local SB = {}

require("s2l_emit_predicates")
local expr_is_string = emit_util.expr_is_string
local expr_is_non_numeric_string = emit_util.expr_is_non_numeric_string
local expr_is_integer = emit_util.expr_is_integer

function SB.single_nonletter_operand(expr)
  if type(expr) ~= 'table' then return false end
  if expr.k == 'lit' then
    if type(expr.value) ~= 'string' or #expr.value ~= 1 then return false end
    local byte = string.byte(expr.value)
    return not ((byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122))
  end
  if expr.k == 'param' then
    return expr.ref ~= nil and expr.ref.single_nonletter == true
  end
  return false
end

SB.cse_pure = { letter_of = true, length = true, join = true, contains = true, num = true, list_index_of = true }

function SB.cse_arg_key(expr)
  if type(expr) ~= 'table' then return nil end
  local k = expr.k
  if k == 'lit' then return 'l' .. type(expr.value) .. ':' .. tostring(expr.value) end
  if k == 'var' then return 'v' .. expr.owner .. ':' .. expr.name end
  if k == 'param' then return 'p' .. expr.name end
  if k == 'list' then return 'L' .. expr.owner .. ':' .. expr.name end
  if k == 'listr' then local lk, ik = SB.cse_arg_key(expr.list), SB.cse_arg_key(expr.idx); if lk and ik then return 'R' .. lk .. ':' .. ik end
  elseif k == 'bin' then
    local lk, rk = SB.cse_arg_key(expr.left), SB.cse_arg_key(expr.right)
    if lk and rk then return 'b' .. expr.op .. ':' .. lk .. ':' .. rk end
  elseif k == 'un' or k == 'len' then
    local vk = SB.cse_arg_key(expr.value)
    if vk then return k .. ':' .. vk end
  end
  return nil
end

function SB.cse_key(expr)
  if type(expr) ~= 'table' or expr.k ~= 'call' then return nil end
  if not SB.cse_pure[expr.name] then return nil end
  local key = expr.name
  for _, arg in ipairs(expr.args or {}) do
    local ak = SB.cse_arg_key(arg)
    if ak == nil then return nil end
    key = key .. '\1' .. ak
  end
  return key
end

function emit_util.list_is_finite(owner, name)
  if owner == 'global' then
    return emit_util.finite_global_lists ~= nil and emit_util.finite_global_lists[name] == true
  end
  return emit_util.active_finite_lists ~= nil and emit_util.active_finite_lists[name] == true
end

function emit_util.list_is_string(owner, name)
  if owner == 'global' then
    return emit_util.string_global_lists ~= nil and emit_util.string_global_lists[name] == true
  end
  return emit_util.active_string_lists ~= nil and emit_util.active_string_lists[name] == true
end

function emit_util.list_is_non_numeric_string(owner, name)
  if owner == 'global' then
    return emit_util.nonnum_string_global_lists ~= nil and
      emit_util.nonnum_string_global_lists[name] == true
  end
  return emit_util.active_nonnum_string_lists ~= nil and
    emit_util.active_nonnum_string_lists[name] == true
end

emit_util.expr_is_string = expr_is_string

function emit_util.expr_is_nonnegative(expr)
  if type(expr) ~= 'table' then return false end
  local value = constant_number(expr)
  if value ~= nil then return value == value and value >= 0 and value ~= math.huge end
  if expr.k == 'len' then return true end
  if expr.k == 'call' then
    if expr.name == 'length' or expr.name == 'list_length' or expr.name == 'list_index_of' then
      return true
    end
    if expr.name == 'mathop' and #expr.args >= 2 and expr.args[1].k == 'lit' and
        type(expr.args[1].value) == 'string' then
      local op = string.lower(string.match(expr.args[1].value, '^%s*(.-)%s*$') or '')
      return op == 'abs' or op == 'sqrt' or op == 'e ^' or op == '10 ^'
    end
  end
  return false
end

function emit_util.expr_is_positive(expr)
  if type(expr) ~= 'table' then return false end
  local value = constant_number(expr)
  if value ~= nil then return value == value and value > 0 and value ~= math.huge end
  return false
end

function emit_util.expr_is_nonzero(expr, local_nonzero, global_nonzero)
  if type(expr) ~= 'table' then return false end
  local value = constant_number(expr)
  if value ~= nil then
    return value == value and value ~= 0 and value ~= math.huge and value ~= -math.huge
  end
  local k = expr.k
  if k == 'lit' then
    local v = expr.value
    if type(v) == 'boolean' then return v end
    if type(v) == 'string' then
      local n = js_number(v)
      return n ~= nil and n == n and n ~= 0 and n ~= math.huge and n ~= -math.huge
    end
    return false
  end
  if k == 'hex' then return expr.value ~= 0 end
  if k == 'var' then
    local known = (expr.owner == 'local') and local_nonzero or global_nonzero
    return known ~= nil and known[expr.name] == true
  end
  if k == 'param' then return expr.ref ~= nil and expr.ref.nonzero == true end
  if k == 'bin' then
    if expr.op == '*' or expr.op == '/' then
      return emit_util.expr_is_nonzero(expr.left, local_nonzero, global_nonzero) and
        emit_util.expr_is_nonzero(expr.right, local_nonzero, global_nonzero)
    end
    return false
  end
  if k == 'call' and expr.name == 'mathop' and #expr.args >= 2 and
      expr.args[1].k == 'lit' and type(expr.args[1].value) == 'string' then
    local op = string.lower(string.match(expr.args[1].value, '^%s*(.-)%s*$') or '')
    if op == 'abs' then
      return emit_util.expr_is_nonzero(expr.args[2], local_nonzero, global_nonzero)
    end
  end
  return false
end

function emit_util.expr_is_finite(expr, local_finite, global_finite, local_nonzero, global_nonzero)
  local rec = function(e)
    return emit_util.expr_is_finite(e, local_finite, global_finite, local_nonzero, global_nonzero)
  end
  if type(expr) ~= 'table' then return false end
  local k = expr.k
  if k == 'lit' then
    local v = expr.value
    if type(v) == 'boolean' then return true end
    if type(v) == 'number' then
      return v == v and v ~= math.huge and v ~= -math.huge
    end
    if type(v) == 'string' then
      local number = js_number(v)
      if number ~= nil then
        return number == number and number ~= math.huge and number ~= -math.huge
      end
      local stripped = string.match(v, '^%s*(.-)%s*$') or ''
      return stripped ~= 'Infinity' and stripped ~= '+Infinity' and stripped ~= '-Infinity'
    end
    return false
  end
  if k == 'hex' then return true end
  if k == 'var' then
    local known = (expr.owner == 'local') and local_finite or global_finite
    return known ~= nil and known[expr.name] == true
  end
  if k == 'param' then return expr.ref ~= nil and expr.ref.finite == true end
  if k == 'len' then return true end
  if k == 'listr' then return emit_util.list_is_finite(expr.list.owner, expr.list.name) end
  if k == 'index' then
    return type(expr.base) == 'table' and expr.base.k == 'list' and
      emit_util.list_is_finite(expr.base.owner, expr.base.name)
  end
  if k == 'coalesce' then return rec(expr.left) and rec(expr.right) end
  if k == 'bin' then
    local op = expr.op
    local function finite_operand(e)
      if rec(e) then return true end
      if type(e) == 'table' and e.k == 'call' and e.name == 'mathop' and
          #(e.args or {}) == 2 and e.args[1].k == 'lit' and
          type(e.args[1].value) == 'string' then
        local math_op = string.lower(string.match(e.args[1].value, '^%s*(.-)%s*$') or '')
        return math_op == 'sin' or math_op == 'cos' or math_op == 'asin' or
          math_op == 'acos' or math_op == 'atan'
      end
      return false
    end
    if op == '+' or op == '-' or op == '*' then
      return finite_operand(expr.left) and finite_operand(expr.right)
    end
    if op == '/' or op == '%' then
      return finite_operand(expr.left) and finite_operand(expr.right) and
        emit_util.expr_is_nonzero(expr.right, local_nonzero, global_nonzero)
    end
    if op == '==' or op == '~=' or op == '<' or op == '>' or op == '<=' or op == '>=' or
        op == 'and' or op == 'or' then
      return true
    end
    return false
  end
  if k == 'un' then
    if expr.op == 'not' then return true end
    return rec(expr.value)
  end
  if k == 'bool' then return true end
  if k == 'call' then
    local name = expr.name
    local args = expr.args or {}
    if name == 'length' or name == 'list_length' or name == 'list_index_of' or
        name == 'current' or name == 'days_since_2000' or name == 'timer' or
        name == 'mouse_x' or name == 'mouse_y' or name == 'loudness' then
      return true
    end
    if name == 'letter_of' then return true end
    if name == 'round' then return #args == 1 and rec(args[1]) end
    if name == 'random' then return #args == 2 and rec(args[1]) and rec(args[2]) end
    if name == 'mathop' and #args == 2 and args[1].k == 'lit' and
        type(args[1].value) == 'string' then
      local op = string.lower(string.match(args[1].value, '^%s*(.-)%s*$') or '')
      if op == 'abs' or op == 'floor' or op == 'ceiling' or op == 'sin' or op == 'cos' or
          op == 'atan' then
        return rec(args[2])
      end
      if op == 'tan' then return false end
      if op == 'sqrt' then return rec(args[2]) and emit_util.expr_is_nonnegative(args[2]) end
      if op == 'ln' or op == 'log' then return rec(args[2]) and emit_util.expr_is_positive(args[2]) end
      if op == 'e ^' or op == '10 ^' then
        local c = constant_number(args[2])
        if c ~= nil then
          local result = op == 'e ^' and math.exp(c) or 10 ^ c
          return result == result and result ~= math.huge and result ~= -math.huge
        end
        return false
      end
      return false
    end
    if name == 'list_item' then
      return #args >= 1 and args[1].k == 'list' and
        emit_util.list_is_finite(args[1].owner, args[1].name)
    end
    if BOOLEAN_CALLS[name] then return true end
    if name == 'num' then return #args == 1 and rec(args[1]) end
    return false
  end
  if k == 'method' then
    return expr.name == 'mouse_x' or expr.name == 'mouse_y' or
      expr.name == 'timer' or expr.name == 'loudness' or
      expr.name == 'current' or expr.name == 'days_since_2000'
  end
  return false
end

function emit_util.expr_is_cast_safe(expr, local_finite, global_finite, local_nonzero, global_nonzero)
  if type(expr) ~= 'table' then return false end
  if static_type(expr) == 'boolean' then return false end
  local k = expr.k
  if k == 'var' then
    local known = (expr.owner == 'local') and (emit_util.active_numeric_locals or {}) or
      (emit_util.numeric_globals or {})
    if not (known ~= nil and known[expr.name] == true) then return false end
  elseif k == 'param' then
    if not (expr.ref ~= nil and expr.ref.numeric == true) then return false end
  elseif k == 'coalesce' then
    if not emit_util.expr_is_cast_safe(expr.left, local_finite, global_finite,
        local_nonzero, global_nonzero) then
      return false
    end
    if not emit_util.expr_is_cast_safe(expr.right, local_finite, global_finite,
        local_nonzero, global_nonzero) then
      return false
    end
  end
  return emit_util.expr_is_finite(expr, local_finite, global_finite, local_nonzero, global_nonzero)
end

-- Scratch's Cast.toNumber maps a NaN result to 0 at every operator input.
-- Expressions that can never produce NaN need no coercion; everything whose
-- result can be NaN (division/modulo, non-finite mathop, nested runtime
-- arithmetic) is wrapped in to_number at the operator boundary.
local function expr_is_nan_free(expr, local_finite, global_finite, local_nonzero, global_nonzero, ctx)
  if type(expr) ~= 'table' then return true end
  local_finite = local_finite or emit_util.active_finite_locals or {}
  global_finite = global_finite or emit_util.finite_globals or {}
  local_nonzero = local_nonzero or emit_util.active_nonzero_locals or {}
  global_nonzero = global_nonzero or emit_util.nonzero_globals or {}
  local function finite(e)
    return emit_util.expr_is_finite(e, local_finite, global_finite, local_nonzero, global_nonzero)
  end
  local function rec(e)
    return expr_is_nan_free(e, local_finite, global_finite, local_nonzero, global_nonzero, ctx)
  end
  local k = expr.k
  if k == 'lit' then
    return type(expr.value) ~= 'number' or expr.value == expr.value
  end
  if k == 'hex' or k == 'var' or k == 'prop' or k == 'len' then
    return true
  end
  if k == 'param' then
    return expr.ref ~= nil and (expr.ref.finite == true or expr.ref.nan_free == true or
      expr.ref.hoist_name ~= nil)
  end
  if k == 'listr' then
    -- An index proven to be inside a list lands on an item that exists; where
    -- every item is a number the value cannot be the "Infinity" text or NaN.
    if range_facts.read_is_number(expr, ctx) then return true end
    local owner, name = expr.list.owner, expr.list.name
    if (list_is_numeric(owner, name) or list_is_number(owner, name)) and
        not emit_util.list_is_finite(owner, name) then
      return false
    end
    return true
  end
  if k == 'bin' then
    local op = expr.op
    if op == '+' or op == '-' then
      return finite(expr.left) or finite(expr.right)
    elseif op == '*' then
      if finite(expr.left) and finite(expr.right) then return true end
      return (finite(expr.left) and emit_util.expr_is_nonzero(expr.left, local_nonzero, global_nonzero)) or
        (finite(expr.right) and emit_util.expr_is_nonzero(expr.right, local_nonzero, global_nonzero))
    elseif op == '/' then
      return (finite(expr.left) and emit_util.expr_is_nonzero(expr.left, local_nonzero, global_nonzero)) or
        (finite(expr.right) and emit_util.expr_is_nonzero(expr.right, local_nonzero, global_nonzero))
    elseif op == '%' then
      return finite(expr.left) and finite(expr.right) and
        emit_util.expr_is_nonzero(expr.right, local_nonzero, global_nonzero)
    end
    return true
  end
  if k == 'call' then
    local name = expr.name
    local args = expr.args or {}
    if name == 'length' or name == 'list_length' or name == 'list_index_of' or
        name == 'round' or name == 'mouse_x' or name == 'mouse_y' or
        name == 'timer' or name == 'loudness' or name == 'current' or
        name == 'days_since_2000' then
      return true
    end
    if name == 'random' and #args == 2 then
      return finite(args[1]) and finite(args[2])
    end
    if name == 'mathop' and #args == 2 and
        args[1].k == 'lit' and type(args[1].value) == 'string' then
      local op = string.lower(string.match(args[1].value, '^%s*(.-)%s*$') or '')
      if op == 'abs' or op == 'floor' or op == 'ceiling' or op == 'atan' or
          op == 'e ^' or op == '10 ^' then
        return true
      end
      if op == 'sin' or op == 'cos' or op == 'tan' then
        return finite(args[2])
      end
      if op == 'sqrt' or op == 'ln' or op == 'log' then
        return finite(args[2]) and emit_util.expr_is_nonnegative(args[2])
      end
      return false
    end
    if name == 'list_item' then
      if #args >= 1 and args[1].k == 'list' and
          list_is_numeric(args[1].owner, args[1].name) and
          not emit_util.list_is_finite(args[1].owner, args[1].name) then
        return false
      end
      return true
    end
    if NUMERIC_CALLS[name] then return false end
    return true
  end
  if k == 'method' then
    return not NUMERIC_METHODS[expr.name]
  end
  if k == 'un' then return true end
  return true
end

emit_util.expr_is_nan_free = expr_is_nan_free

-- A comparison reads the canonical variable value, not its numeric shadow:
-- a variable that can hold NaN compares as the string "NaN" in Scratch, while
-- the shadow has already normalised it to 0.
emit_util.cmp_operand_nan_free = function(expr, ctx)
  if type(expr) == 'table' and expr.k == 'var' then
    local local_finite = emit_util.active_finite_locals or {}
    local global_finite = emit_util.finite_globals or {}
    local local_nonzero = emit_util.active_nonzero_locals or {}
    local global_nonzero = emit_util.nonzero_globals or {}
    return emit_util.expr_is_finite(expr, local_finite, global_finite,
      local_nonzero, global_nonzero)
  end
  if type(expr) == 'table' and expr.k == 'param' then
    return expr.ref ~= nil and (expr.ref.finite == true or expr.ref.nan_free == true)
  end
  return expr_is_nan_free(expr, nil, nil, nil, nil, ctx)
end

-- Expressions with no PRNG advance are safe to drop or to move inside a
-- range check: Scratch evaluates a block's inputs even when the operation is
-- a no-op, but a pure input has no observable effect.
function emit_util.expr_without_random(expr)
  if type(expr) ~= 'table' then return true end
  local k = expr.k
  if k == 'call' then
    if expr.name == 'random' then return false end
    for _, arg in ipairs(expr.args or {}) do
      if not emit_util.expr_without_random(arg) then return false end
    end
    return true
  elseif k == 'bin' or k == 'coalesce' then
    return emit_util.expr_without_random(expr.left) and emit_util.expr_without_random(expr.right)
  elseif k == 'un' or k == 'bool' or k == 'len' then
    return emit_util.expr_without_random(expr.value)
  elseif k == 'index' then
    return emit_util.expr_without_random(expr.base) and emit_util.expr_without_random(expr.index)
  elseif k == 'listr' then
    return emit_util.expr_without_random(expr.idx)
  elseif k == 'table' then
    for _, item in ipairs(expr.items or {}) do
      if not emit_util.expr_without_random(item) then return false end
    end
    return true
  elseif k == 'method' or k == 'tcall' then
    for _, arg in ipairs(expr.args or {}) do
      if not emit_util.expr_without_random(arg) then return false end
    end
    return true
  end
  return true
end

local num_operand_text, str_operand_text, emit_comparison, emit_mathop

local function emit_expr(expr, ctx, parent, form, outer_coerced)
  parent = parent or 0
  form = form or 'auto'
  if ctx.opt >= 1 then expr = fold_expr(expr) end
  if type(expr) ~= 'table' then return '""' end
  if ctx.cse ~= nil then
    local key = SB.cse_key(expr)
    if key ~= nil then
      local name = ctx.cse[key]
      if name ~= nil then return name end
    end
  end
  local k = expr.k
  if k == 'lit' then
    if form == 'num' and type(expr.value) == 'string' then
      local number = js_number(expr.value)
      if number ~= nil then return lua_value(number) end
    end
    return lua_value(expr.value)
  end
  if k == 'hex' then return string.format('0x%06X', expr.value) end
  if k == 'var' then
    local builder = ctx.builders and ctx.builders[expr.owner .. '\0' .. expr.name]
    if builder then
      local text = 'table.concat(' .. builder.local_name .. ')'
      if form == 'num' then return 'to_number(' .. text .. ')' end
      if form == 'str' then return 'string.lower(' .. text .. ')' end
      return text
    end
    if form == 'num' then return var_num_text(ctx, expr.owner, expr.name) end
    if form == 'str' then return var_str_text(ctx, expr.owner, expr.name) end
    return var_text(ctx, expr.owner, expr.name)
  end
  if k == 'list' then return list_text(ctx, expr.owner, expr.name) end
  if k == 'prop' then return field_access(ctx.receiver, expr.name) end
  if k == 'index' then
    return emit_expr(expr.base, ctx, 8) .. '[' .. emit_expr(expr.index, ctx) .. ']'
  end
  if k == 'coalesce' then
    return '(' .. emit_expr(expr.left, ctx) .. ' or ' .. emit_expr(expr.right, ctx) .. ')'
  end
  if k == 'listr' then
    -- Raw reads see the empty string Scratch returns for a missing item; a
    -- numeric read may read a missing item as 0 when every item is numeric.
    local owner, name = expr.list.owner, expr.list.name
    -- scratch-vm coerces the index to a number, so `item ("1") of list` is
    -- item 1. A variable index has to be read through the numeric shadow:
    -- a Lua table indexed with the string "1" is nil, and a project that
    -- stores a string index (Mast 3D's TextImage decoder seeds `i` with "1")
    -- would silently read nothing and desync its whole decode.
    local idx_text = emit_expr(expr.idx, ctx, 8, 'num')
    if expr.floor and not range_facts.expr_is_integer(expr.idx, ctx) then
      idx_text = 'math.floor(' .. idx_text .. ')'
    end
    local list_text = emit_expr(expr.list, ctx, 8)
    local read = list_text .. '[' .. idx_text .. ']'
    -- An index proven to be at least 1 and at most the list length always
    -- finds an item, so the read needs no missing-item fallback.
    local in_range = range_facts.index_bounds(owner, name, expr.idx, ctx) and not expr.floor
    if form == 'num' then
      if list_is_number(owner, name) then
        if in_range then return read end
        local value = '(' .. read .. ' or 0)'
        if emit_util.list_is_finite(owner, name) then return value end
        return 'to_number(' .. value .. ')'
      elseif list_is_numeric(owner, name) then
        if in_range then return '(' .. read .. ' + 0)' end
        local value = '(' .. read .. ' or 0)'
        if emit_util.list_is_finite(owner, name) then return '(' .. value .. ' + 0)' end
        return 'to_number(' .. value .. ')'
      end
      -- A numeric list holds numbers and numeric strings, so a proven index
      -- still needs the numeric coercion here: the item itself may be a string.
      -- A list item is a string or a number, and every other Scratch input
      -- coerces it the same way: a missing item and a non-numeric string both
      -- read as 0.  tonumber already does exactly that, so the numeric read
      -- needs no runtime coercion call at all.
      return '(tonumber(' .. read .. ' or "") or 0)'
    end
    -- A raw read of an existing item is the item itself; only a missing one
    -- needs the empty-string fallback.
    if in_range then return read end
    return '(' .. read .. ' or "")'
  end
  if k == 'len' then return '#' .. emit_expr(expr.value, ctx, 8) end
  if k == 'table' then
    if #expr.items == 0 then return '{}' end
    local parts = {}
    for _, item in ipairs(expr.items) do parts[#parts + 1] = emit_expr(item, ctx) end
    return '{ ' .. table.concat(parts, ', ') .. ' }'
  end
  if k == 'bin' then
    local op = expr.op
    if op == '-' and type(expr.left) == 'table' and expr.left.k == 'lit' then
      local lv = expr.left.value
      local ln = type(lv) == 'number' and lv or
        (type(lv) == 'string' and js_number(lv) or nil)
      if ln == 0 then
        local right = num_operand_text(expr.right, ctx, 7)
        if string.sub(right, 1, 1) == '-' then right = '(' .. right .. ')' end
        local text = '-' .. right
        if 7 < parent then return '(' .. text .. ')' end
        return text
      end
    end
    local left_type = static_type(expr.left)
    local right_type = static_type(expr.right)
    if op == '*' then
      local left_const = constant_number(expr.left)
      local right_const = constant_number(expr.right)
      if left_const == 1 then
        return num_operand_text(expr.right, ctx, parent)
      end
      if right_const == 1 then
        return num_operand_text(expr.left, ctx, parent)
      end
      if left_const == -1 or right_const == -1 then
        local other = left_const == -1 and expr.right or expr.left
        local text = num_operand_text(other, ctx, 7)
        if string.sub(text, 1, 1) == '-' then text = '(' .. text .. ')' end
        text = '-' .. text
        if 7 < parent then return '(' .. text .. ')' end
        return text
      end
    end
    if ARITHMETIC_HELPERS[op] then
      local precedence = BINARY_PRECEDENCE[op] or 0
      local adjust = NON_ASSOCIATIVE_RIGHT[op] and 1 or 0
      local skip_left = outer_coerced and (op == '*' or op == '/' or op == '%')
      local skip_right = outer_coerced and (op == '*' or op == '%')
      local left = num_operand_text(expr.left, ctx, precedence + adjust, skip_left)
      local right
      if op == '%' then
        -- Lua raises on an integer modulo zero while JavaScript (and
        -- Scratch) yield NaN. A floating divisor selects Lua's float modulo
        -- path; a nonzero literal keeps the native integer form.
        local literal
        if type(expr.right) == 'table' and expr.right.k == 'lit' then
          if type(expr.right.value) == 'number' then
            literal = expr.right.value
          elseif type(expr.right.value) == 'string' then
            literal = js_number(expr.right.value)
          end
        end
        if literal ~= nil then
          if literal ~= literal then
            right = lua_value(literal)
          elseif literal ~= 0 then
            right = num_operand_text(expr.right, ctx, precedence + adjust, skip_right)
          else
            right = '0.0'
          end
        else
          right = '(' .. num_operand_text(expr.right, ctx, 0, skip_right) .. ' + 0.0)'
        end
      else
        right = num_operand_text(expr.right, ctx, precedence + adjust, skip_right)
      end
      local text = left .. ' ' .. op .. ' ' .. right
      if precedence < parent then return '(' .. text .. ')' end
      return text
    elseif COMPARISON_HELPERS[op] then
      if not (left_type == 'number' and right_type == 'number')
          or not emit_util.cmp_operand_nan_free(expr.left, ctx) or not emit_util.cmp_operand_nan_free(expr.right, ctx) then
        return COMPARISON_HELPERS[op] .. '(' ..
          emit_expr(expr.left, ctx) .. ', ' .. emit_expr(expr.right, ctx) .. ')'
      end
    elseif op == 'and' or op == 'or' then
      if not (left_type == 'boolean' and right_type == 'boolean') then
        local text = 'truthy(' .. emit_expr(expr.left, ctx) .. ') ' .. op .. ' truthy(' ..
          emit_expr(expr.right, ctx) .. ')'
        local precedence = BINARY_PRECEDENCE[op] or 0
        if precedence < parent then return '(' .. text .. ')' end
        return text
      end
    elseif op == '..' then
      if not (expr_is_string(expr.left, ctx) and expr_is_string(expr.right, ctx)) then
        return 'join(' .. emit_expr(expr.left, ctx) .. ', ' ..
          emit_expr(expr.right, ctx) .. ')'
      end
    end
    local precedence = BINARY_PRECEDENCE[op] or 0
    local left = emit_expr(expr.left, ctx, precedence + (RIGHT_ASSOCIATIVE[op] and 1 or 0))
    local right = emit_expr(expr.right, ctx, precedence + (NON_ASSOCIATIVE_RIGHT[op] and 1 or 0))
    local text = left .. ' ' .. op .. ' ' .. right
    if precedence < parent then return '(' .. text .. ')' end
    return text
  end
  if k == 'un' then
    if expr.op == 'not' and static_type(expr.value) ~= 'boolean' then
      local text = 'not truthy(' .. emit_expr(expr.value, ctx) .. ')'
      if 7 < parent then return '(' .. text .. ')' end
      return text
    end
    local text = expr.op .. ' ' .. emit_expr(expr.value, ctx, 7)
    if 7 < parent then return '(' .. text .. ')' end
    return text
  end
  if k == 'call' then
    if COMPARISON_CALL_OPS[expr.name] and #expr.args == 2 then
      return emit_comparison(COMPARISON_CALL_OPS[expr.name], expr.args[1], expr.args[2], ctx, parent)
    end
    -- Scratch rounds half up, which is exactly floor(x + 0.5) for negatives too.
    if expr.name == 'round' and #expr.args == 1 then
      return 'math.floor(' .. num_operand_text(expr.args[1], ctx, 0, outer_coerced) .. ' + 0.5)'
    end
    if expr.name == 'mathop' and #expr.args == 2 and
        expr.args[1].k == 'lit' and type(expr.args[1].value) == 'string' then
      local folded = emit_mathop(expr.args[1].value, expr.args[2], ctx, parent, outer_coerced)
      if folded ~= nil then return folded end
    end
    if expr.name == 'length' and #expr.args == 1 and expr_is_string(expr.args[1], ctx) then
      return '#' .. emit_expr(expr.args[1], ctx, 8)
    end
    if expr.name == 'to_string' and #expr.args == 1 and expr_is_string(expr.args[1], ctx) then
      return emit_expr(expr.args[1], ctx, parent)
    end
    if expr.name == 'join' and #expr.args == 2 and
        expr_is_string(expr.args[1], ctx) and expr_is_string(expr.args[2], ctx) then
      local left_arg, right_arg = expr.args[1], expr.args[2]
      local function empty_literal(arg)
        return type(arg) == 'table' and arg.k == 'lit' and arg.value == ''
      end
      if empty_literal(left_arg) then return emit_expr(right_arg, ctx, parent) end
      if empty_literal(right_arg) then return emit_expr(left_arg, ctx, parent) end
      local precedence = BINARY_PRECEDENCE['..'] or 4
      local lhs = emit_expr(left_arg, ctx, precedence + 1)
      local rhs = emit_expr(right_arg, ctx, precedence)
      local text = lhs .. ' .. ' .. rhs
      if precedence < parent then return '(' .. text .. ')' end
      return text
    end
    if expr.name == 'list_item' and #expr.args == 2 then
      local list_arg, index_arg = expr.args[1], expr.args[2]
      if type(list_arg) == 'table' and list_arg.k == 'list' and
          num_form_is_number(index_arg) then
        local owner, name = list_arg.owner, list_arg.name
        if list_is_numeric(owner, name) or list_is_number(owner, name) or
            emit_util.list_is_finite(owner, name) then
          local list_value = emit_expr(list_arg, ctx, 8)
          local index_value = emit_expr(index_arg, ctx, 0, 'num')
          return '(' .. list_value .. '[math.floor(' .. index_value .. ')] or "")'
        end
      end
    end
    if expr.name == 'letter_of' and #expr.args == 2 then
      local index = expr.args[1]
      local text = expr.args[2]
      local position
      if type(index) == 'table' and index.k == 'lit' then
        if type(index.value) == 'number' then position = index.value
        elseif type(index.value) == 'string' then position = js_number(index.value) end
      end
      if position ~= nil and position == math.floor(position) and
          position >= 1 and position < 9007199254740992 then
        local target
        if expr_is_string(text, ctx) then
          target = emit_expr(text, ctx, 8)
        else
          target = 'to_string(' .. emit_expr(text, ctx) .. ')'
        end
        return 'string.sub(' .. target .. ', ' .. string.format('%.0f', position) .. ', ' ..
          string.format('%.0f', position) .. ')'
      end
    end
    local parts = {}
    for _, arg in ipairs(expr.args) do parts[#parts + 1] = emit_expr(arg, ctx) end
    if RECEIVER_METHODS[expr.name] then
      return method_text(ctx.receiver or 'self', expr.name, parts)
    end
    if HELPER_CALLS[expr.name] then
      return HELPER_CALLS[expr.name] .. '(' .. table.concat(parts, ', ') .. ')'
    end
    return expr.name .. '(' .. table.concat(parts, ', ') .. ')'
  end
  if k == 'method' then
    local parts = {}
    for index, arg in ipairs(expr.args) do
      local form = numeric_method_arg(expr.name, index) and 'num' or nil
      parts[#parts + 1] = emit_expr(arg, ctx, 0, form)
    end
    return method_text(ctx.receiver, expr.name, parts)
  end
  if k == 'tcall' then
    local parts = {}
    for _, arg in ipairs(expr.args) do parts[#parts + 1] = emit_expr(arg, ctx) end
    if expr.name == 'list_delete_all' then
      return 'list_delete_all(' .. table.concat(parts, ', ') .. ')'
    end
    return 'table.' .. expr.name .. '(' .. table.concat(parts, ', ') .. ')'
  end
  if k == 'bool' then
    if static_type(expr.value) == 'boolean' then return emit_expr(expr.value, ctx) end
    return 'truthy(' .. emit_expr(expr.value, ctx) .. ')'
  end
  if k == 'param' then
    if form == 'num' then
      if expr.ref and expr.ref.hoist_name then return expr.ref.hoist_name end
      if expr.ref and expr.ref.numeric then return expr.name end
      return 'to_number(' .. expr.name .. ')'
    end
    return expr.name
  end
  if k == 'unsupported' then return 'nil' end
  return '""'
end

local NUM_WRAP = 'to_number('
local function strip_outer_parens(text)
  while #text >= 2 and string.sub(text, 1, 1) == '(' and string.sub(text, -1) == ')' do
    local depth = 0
    local wraps = true
    for i = 1, #text do
      local c = string.sub(text, i, i)
      if c == '(' then
        depth = depth + 1
      elseif c == ')' then
        depth = depth - 1
        if depth == 0 and i < #text then
          wraps = false
          break
        end
      end
    end
    if not wraps then break end
    text = string.sub(text, 2, -2)
  end
  return text
end
emit_util.num_wrap = function(text)
  text = strip_outer_parens(text)
  if string.sub(text, 1, #NUM_WRAP) == NUM_WRAP and string.sub(text, -1) == ')' then
    local depth = 0
    for i = #NUM_WRAP, #text do
      local c = string.sub(text, i, i)
      if c == '(' then
        depth = depth + 1
      elseif c == ')' then
        depth = depth - 1
        if depth == 0 then
          if i == #text then return text end
          break
        end
      end
    end
  end
  return NUM_WRAP .. text .. ')'
end

local MATHOP_FOLDS = { abs = 'math.abs', floor = 'math.floor', ceiling = 'math.ceil', sqrt = 'math.sqrt', ln = 'math.log' }

local TRIG_WRAPPERS = { sin = true, cos = true, tan = true, asin = true, acos = true, atan = true }

function num_operand_text(expr, ctx, parent, skip_wrap)
  if type(expr) == 'table' and expr.k == 'var' then
    return emit_expr(expr, ctx, parent, 'num')
  end
  if type(expr) == 'table' and expr.k == 'param' and expr.ref and expr.ref.hoist_name then
    return expr.ref.hoist_name
  end
  if static_type(expr) == 'boolean' then
    if type(expr) == 'table' and expr.k == 'param' then
      return emit_util.num_wrap(emit_expr(expr, ctx))
    end
    return '(' .. emit_expr(expr, ctx) .. ' and 1 or 0)'
  end
  if type(expr) == 'table' and expr.k == 'lit' and type(expr.value) == 'string' then
    local number = js_number(expr.value)
    if number ~= nil then return lua_value(number) end
    return emit_util.num_wrap(lua_value(expr.value))
  end
  if type(expr) == 'table' and expr.k == 'listr' then
    local owner, name = expr.list.owner, expr.list.name
    if list_is_numeric(owner, name) or emit_util.list_is_finite(owner, name) then
      return emit_expr(expr, ctx, parent, 'num')
    end
  end
  if num_form_is_number(expr) then
    if expr_is_nan_free(expr) then return emit_expr(expr, ctx, parent, 'num', skip_wrap) end
    if skip_wrap then return emit_expr(expr, ctx, parent, 'num', true) end
    if type(expr) == 'table' and expr.k == 'bin' and ARITHMETIC_HELPERS[expr.op] then
      return emit_util.num_wrap(emit_expr(expr, ctx, 0, 'num', true))
    end
    return emit_util.num_wrap(emit_expr(expr, ctx, 0, 'num'))
  end
  return emit_util.num_wrap(emit_expr(expr, ctx))
end

function str_operand_text(expr, ctx, parent)
  if type(expr) == 'table' and expr.k == 'var' then
    return emit_expr(expr, ctx, parent, 'str')
  end
  if type(expr) == 'table' and expr.k == 'lit' and type(expr.value) == 'string' then
    return lua_string(string.lower(expr.value))
  end
  if expr_is_string(expr, ctx) then
    return 'string.lower(' .. emit_expr(expr, ctx) .. ')'
  end
  return 'string.lower(tostring(' .. emit_expr(expr, ctx) .. '))'
end

function emit_comparison(op, left, right, ctx, parent)
  if (op == '==' or op == '~=') and static_type(left) == 'boolean' and
      static_type(right) == 'boolean' then
    local precedence = BINARY_PRECEDENCE[op] or 0
    local lhs = emit_expr(left, ctx, precedence + 1)
    local rhs = emit_expr(right, ctx, precedence + 1)
    local text = lhs .. ' ' .. op .. ' ' .. rhs
    if precedence < parent then return '(' .. text .. ')' end
    return text
  end
  if op == '==' or op == '~=' then
    local other, target
    if type(left) == 'table' and left.k == 'call' and left.name == 'letter_of' and
        SB.single_nonletter_operand(right) then
      other, target = left, right
    elseif type(right) == 'table' and right.k == 'call' and right.name == 'letter_of' and
        SB.single_nonletter_operand(left) then
      other, target = right, left
    end
    if other ~= nil then
      -- letter_of yields "" or one character, so against a single non-letter
      -- character case folding and numeric coercion cannot change equality.
      local precedence = BINARY_PRECEDENCE[op] or 0
      local lhs = other == left and emit_expr(left, ctx, precedence + 1) or
        emit_expr(right, ctx, precedence + 1)
      local rhs = other == left and emit_expr(right, ctx, precedence + 1) or
        emit_expr(left, ctx, precedence + 1)
      local text = lhs .. ' ' .. op .. ' ' .. rhs
      if precedence < parent then return '(' .. text .. ')' end
      return text
    end
  end
  local left_class = cmp_class(left, ctx)
  local right_class = cmp_class(right, ctx)
  if left_class == 'dyn' and expr_is_non_numeric_string(left, ctx) then left_class = 'str' end
  if right_class == 'dyn' and expr_is_non_numeric_string(right, ctx) then right_class = 'str' end
  local precedence = BINARY_PRECEDENCE[op] or 0
  local mixed_number_text = (left_class == 'num' and right_class == 'str') or
      (left_class == 'str' and right_class == 'num')
  if (left_class ~= 'num' and right_class ~= 'num' and left_class ~= 'str' and right_class ~= 'str')
      or ((left_class == 'num') ~= (right_class == 'num') and not
      (left_class == 'str' or right_class == 'str'))
      or mixed_number_text
      or (left_class == 'num' and not emit_util.cmp_operand_nan_free(left, ctx))
      or (right_class == 'num' and not emit_util.cmp_operand_nan_free(right, ctx)) then
    -- Scratch compares both operands as numbers first and only falls back to
    -- a case-insensitive string compare when one is NaN, so any operand whose
    -- type is not provable keeps the helper: a native < would sort strings
    -- lexicographically, and "-0.65" < "-inf" is true that way.
    local helper = ({ ['=='] = 'eq', ['~='] = 'neq', ['<'] = 'lt', ['>'] = 'gt',
                      ['<='] = 'le', ['>='] = 'ge' })[op]
    return helper .. '(' .. emit_expr(left, ctx) .. ', ' .. emit_expr(right, ctx) .. ')'
  end
  local lhs, rhs
  if left_class == 'str' or right_class == 'str' or (left_class ~= 'num' and right_class ~= 'num') then
    lhs = str_operand_text(left, ctx, precedence + 1)
    rhs = str_operand_text(right, ctx, precedence + 1)
  else
    lhs = num_operand_text(left, ctx, precedence + 1)
    rhs = num_operand_text(right, ctx, precedence + 1)
  end
  local text = lhs .. ' ' .. op .. ' ' .. rhs
  if precedence < parent then return '(' .. text .. ')' end
  return text
end

function emit_mathop(operator, operand, ctx, parent, outer_coerced)
  local op = string.lower(string.match(operator, '^%s*(.-)%s*$') or operator)
  if (op == 'floor' or op == 'ceiling') and expr_is_integer(operand) then return num_operand_text(operand, ctx, parent, outer_coerced) end
  if op == 'abs' and emit_util.expr_is_nonnegative(operand) then return num_operand_text(operand, ctx, parent, outer_coerced) end
  if MATHOP_FOLDS[op] then
    return MATHOP_FOLDS[op] .. '(' .. num_operand_text(operand, ctx, 0,
      outer_coerced and (op == 'abs' or op == 'floor' or op == 'ceiling' or op == 'sqrt')) .. ')'
  end
  if op == 'log' then
    -- scratch-vm computes Math.log(n) / Math.LN10; Lua's math.log(n, 10)
    -- uses log10 and can differ in the last bit (log(1000) is 3, not
    -- 2.9999999999999996).
    local text = 'math.log(' .. num_operand_text(operand, ctx, 0) .. ') / math.log(10)'
    if 6 < (parent or 0) then return '(' .. text .. ')' end
    return text
  end
  if op == 'e ^' then
    return 'math.exp(' .. num_operand_text(operand, ctx, 0) .. ')'
  end
  if op == '10 ^' then
    return '10 ^ (' .. num_operand_text(operand, ctx, 0) .. ')'
  end
  if TRIG_WRAPPERS[op] then
    local arg
    if type(operand) == 'table' and operand.k == 'var' then
      arg = emit_expr(operand, ctx, 0, 'num')
    else
      arg = emit_expr(operand, ctx)
    end
    return op .. '(' .. arg .. ')'
  end
  return nil
end

M.emit_expr = emit_expr
M.num_operand_text = num_operand_text
M.cse_key = SB.cse_key

return M
