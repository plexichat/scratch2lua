-- String, integer-shape and repeatability predicates shared by the emitter
-- and classifier.

local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local S = require("s2l_state")
local CLASS = S.CLASS
local emit_util = S.emit_util
local list_is_number = S.list_is_number
local list_is_numeric = S.list_is_numeric
local util = require("s2l_util")
local js_number = util.js_number
local types = require("s2l_types")
local static_type = types.static_type
local constant_number = types.constant_number
local NUMERIC_CALLS = types.NUMERIC_CALLS
local BOOLEAN_CALLS = types.BOOLEAN_CALLS
local NUMERIC_METHODS = types.NUMERIC_METHODS
local range_facts = require("s2l_range_facts")

local STRING_CALLS = {
  to_string = true, join = true, letter_of = true, list_contents = true,
  answer = true, username = true,
}
local STRING_METHODS = {
  answer = true, username = true, costume_name = true, backdrop_name = true,
}
local STRING_PROPS = { costume_name = true, backdrop_name = true }
local INTEGER_CALLS = { length = true, list_length = true, list_index_of = true, round = true }
local NON_REPEATABLE_CALLS = {
  random = true, timer = true, current = true, days_since_2000 = true,
  mouse_x = true, mouse_y = true, loudness = true,
}
local FINITE_CALLS = {
  length = true, list_length = true, list_index_of = true, current = true,
  days_since_2000 = true, timer = true, mouse_x = true, mouse_y = true,
  loudness = true, letter_of = true,
}
local FINITE_METHODS = {
  mouse_x = true, mouse_y = true, timer = true, loudness = true,
  current = true, days_since_2000 = true,
}
local NAN_FREE_CALLS = {
  length = true, list_length = true, list_index_of = true, round = true,
  mouse_x = true, mouse_y = true, timer = true, loudness = true,
  current = true, days_since_2000 = true, to_number = true,
}
local TRIG_FINITE_MATHOPS = { atan = true }
local type = type

local function range_fact(expr, ctx)
  local state = ctx and ctx.range
  if not state then return nil end
  return range_facts.expr_fact(expr, state)
end

local function range_is_finite(expr, ctx)
  local fact = range_fact(expr, ctx)
  if fact == nil or fact.lo == nil or fact.hi == nil then return false end
  local lo, hi = fact.lo, fact.hi
  return lo == lo and hi == hi and lo ~= math.huge and lo ~= -math.huge and
    hi ~= math.huge and hi ~= -math.huge
end

local function range_is_nonzero(expr, ctx)
  local fact = range_fact(expr, ctx)
  if fact == nil then return false end
  if fact.lo ~= nil and fact.lo > 0 then return true end
  if fact.hi ~= nil and fact.hi < 0 then return true end
  return false
end

local function range_is_nonnegative(expr, ctx)
  local fact = range_fact(expr, ctx)
  return fact ~= nil and fact.lo ~= nil and fact.lo >= 0
end

emit_util.range_is_finite = range_is_finite
emit_util.range_is_nonzero = range_is_nonzero
emit_util.range_is_nonnegative = range_is_nonnegative

local function non_numeric_string_literal(text)
  if text == '' then return true end
  local first = string.byte(text, 1)
  return not ((first >= 48 and first <= 57) or first == 73 or first == 43 or
    first == 45 or first == 46 or first == 32 or (first >= 9 and first <= 13))
end

emit_util.non_numeric_string_literal = non_numeric_string_literal

local function expr_is_non_numeric_string(expr, ctx)
  if type(expr) ~= 'table' then return false end
  local k = expr.k
  if k == 'lit' then
    return type(expr.value) == 'string' and non_numeric_string_literal(expr.value)
  end
  if k == 'var' then
    if expr.owner == 'luavar' then return expr.nonnum_string == true end
    local known
    if expr.owner == 'local' then
      known = emit_util.active_nonnum_string_locals
    else
      known = emit_util.nonnum_string_globals
    end
    return known ~= nil and known[expr.name] == true
  end
  if k == 'bin' then
    return expr.op == '..' and expr_is_non_numeric_string(expr.left, ctx) and
      expr_is_non_numeric_string(expr.right, ctx)
  end
  if k == 'call' then
    local name = expr.name
    local args = expr.args or {}
    if name == 'join' and #args == 2 then
      return expr_is_non_numeric_string(args[1], ctx) and
        expr_is_non_numeric_string(args[2], ctx)
    end
    if name == 'to_string' and #args == 1 then
      return expr_is_non_numeric_string(args[1], ctx)
    end
    if name == 'list_item' and #args >= 1 then
      local list_arg = args[1]
      return type(list_arg) == 'table' and list_arg.k == 'list' and
        emit_util.list_is_non_numeric_string ~= nil and
        emit_util.list_is_non_numeric_string(list_arg.owner, list_arg.name) == true
    end
    return false
  end
  if k == 'param' then
    return expr.ref ~= nil and expr.ref.nonnum_string == true
  end
  if k == 'listr' then
    local owner, name = expr.list.owner, expr.list.name
    return emit_util.list_is_non_numeric_string ~= nil and
      emit_util.list_is_non_numeric_string(owner, name) == true
  end
  if k == 'coalesce' then
    return expr_is_non_numeric_string(expr.left, ctx) and
      expr_is_non_numeric_string(expr.right, ctx)
  end
  return false
end

emit_util.expr_is_non_numeric_string = expr_is_non_numeric_string

local function expr_is_string(expr, ctx)
  if type(expr) ~= 'table' then return false end
  local k = expr.k
  if k == 'lit' then
    return type(expr.value) == 'string'
  end
  if k == 'var' then
    if expr.owner == 'luavar' then return expr.string_value == true end
    local known, nonnum
    if expr.owner == 'local' then
      known = emit_util.active_string_locals
      nonnum = emit_util.active_nonnum_string_locals
    else
      known = emit_util.string_globals
      nonnum = emit_util.nonnum_string_globals
    end
    if known ~= nil and known[expr.name] == true then return true end
    return nonnum ~= nil and nonnum[expr.name] == true
  end
  if k == 'bin' then
    return expr.op == '..'
  end
  if k == 'call' then
    local name = expr.name
    if STRING_CALLS[name] then return true end
    if name == 'list_item' and #(expr.args or {}) >= 1 then
      local list_arg = expr.args[1]
      return type(list_arg) == 'table' and list_arg.k == 'list' and
        emit_util.list_is_string ~= nil and
        emit_util.list_is_string(list_arg.owner, list_arg.name) == true
    end
    return false
  end
  if k == 'param' then
    return expr.ref ~= nil and (expr.ref.string_value == true or expr.ref.nonnum_string == true)
  end
  if k == 'listr' then
    local owner, name = expr.list.owner, expr.list.name
    return (emit_util.list_is_string ~= nil and emit_util.list_is_string(owner, name) == true) or
      (emit_util.list_is_non_numeric_string ~= nil and
        emit_util.list_is_non_numeric_string(owner, name) == true)
  end
  if k == 'coalesce' then
    return expr_is_string(expr.left, ctx) and expr_is_string(expr.right, ctx)
  end
  if k == 'method' then
    if expr.name == 'of' then
      return static_type(expr) == 'string'
    end
    return STRING_METHODS[expr.name] == true
  end
  if k == 'prop' then
    return STRING_PROPS[expr.name] == true
  end
  if k == 'tcall' then
    return expr.name == 'concat'
  end
  return false
end

emit_util.expr_is_string = expr_is_string

function emit_util.var_is_string(owner, name)
  if owner == 'local' then
    local known = emit_util.active_string_locals
    if known ~= nil and known[name] == true then return true end
    local nonnum = emit_util.active_nonnum_string_locals
    return nonnum ~= nil and nonnum[name] == true
  end
  local known = emit_util.string_globals
  if known ~= nil and known[name] == true then return true end
  local nonnum = emit_util.nonnum_string_globals
  return nonnum ~= nil and nonnum[name] == true
end

local mathop_name_cache = setmetatable({}, { __mode = 'k' })
local function mathop_name(lit)
  local cached = mathop_name_cache[lit]
  if cached then return cached end
  local name = string.lower(string.match(lit.value, '^%s*(.-)%s*$') or '')
  mathop_name_cache[lit] = name
  return name
end
emit_util.mathop_name = mathop_name

local integer_cache = setmetatable({}, { __mode = 'k' })
local function expr_is_integer(expr)
  if type(expr) ~= 'table' then return false end
  local k = expr.k
  if k == 'len' or k == 'hex' then return true end
  if k == 'lit' then
    local value = constant_number(expr)
    return value ~= nil and value == value and value ~= math.huge and
      value ~= -math.huge and value == math.floor(value)
  end
  if k == 'call' then
    local name = expr.name
    if INTEGER_CALLS[name] then return true end
    if name == 'mathop' and #(expr.args or {}) == 2 and
        expr.args[1].k == 'lit' and type(expr.args[1].value) == 'string' then
      local op = mathop_name(expr.args[1])
      if op == 'floor' or op == 'ceiling' or op == 'round' then return true end
      if op == 'abs' then
        local cached = integer_cache[expr]
        if cached ~= nil then return cached end
        local result = expr_is_integer(expr.args[2])
        integer_cache[expr] = result
        return result
      end
    end
  end
  return false
end

emit_util.expr_is_integer = expr_is_integer

local repeatable_cache = setmetatable({}, { __mode = 'k' })
local function expr_repeatable(expr)
  if type(expr) ~= 'table' then return true end
  local k = expr.k
  if k == 'lit' or k == 'hex' or k == 'var' or k == 'list' or k == 'prop' or k == 'param' then
    return true
  end
  local cached = repeatable_cache[expr]
  if cached ~= nil then return cached end
  local result
  if k == 'bin' or k == 'coalesce' then
    result = expr_repeatable(expr.left) and expr_repeatable(expr.right)
  elseif k == 'un' or k == 'bool' or k == 'len' then
    result = expr_repeatable(expr.value)
  elseif k == 'listr' then
    result = expr_repeatable(expr.idx)
  elseif k == 'index' then
    result = expr_repeatable(expr.base) and expr_repeatable(expr.index)
  elseif k == 'call' or k == 'tcall' then
    if NON_REPEATABLE_CALLS[expr.name] then
      result = false
    else
      result = true
      local args = expr.args
      if args then
        for i = 1, #args do
          if not expr_repeatable(args[i]) then result = false break end
        end
      end
    end
  else
    result = false
  end
  repeatable_cache[expr] = result
  return result
end
emit_util.expr_repeatable = expr_repeatable

local NO_NUMBER = {}
local literal_number_cache = setmetatable({}, { __mode = 'k' })
local function literal_number(lit)
  local cached = literal_number_cache[lit]
  if cached == nil then
    local n = js_number(lit.value)
    cached = n == nil and NO_NUMBER or n
    literal_number_cache[lit] = cached
  end
  if cached == NO_NUMBER then return nil end
  return cached
end
emit_util.literal_number = literal_number

local literal_finite_cache = setmetatable({}, { __mode = 'k' })

local finite_expr
local finite_or_nan_expr
finite_expr = function(expr, local_finite, global_finite, local_nonzero, global_nonzero)
  if type(expr) ~= 'table' then return false end
  local k = expr.k
  if k == 'lit' then
    local cached = literal_finite_cache[expr]
    if cached ~= nil then return cached end
    local v = expr.value
    local result
    local vt = type(v)
    if vt == 'boolean' then
      result = true
    elseif vt == 'number' then
      result = v == v and v ~= math.huge and v ~= -math.huge
    elseif vt == 'string' then
      local number = literal_number(expr)
      if number ~= nil then
        result = number == number and number ~= math.huge and number ~= -math.huge
      else
        local stripped = string.match(v, '^%s*(.-)%s*$') or ''
        result = stripped ~= 'Infinity' and stripped ~= '+Infinity' and stripped ~= '-Infinity'
      end
    else
      result = false
    end
    literal_finite_cache[expr] = result
    return result
  end
  if k == 'var' then
    local known = (expr.owner == 'local') and local_finite or global_finite
    return known ~= nil and known[expr.name] == true
  end
  if k == 'hex' or k == 'len' then return true end
  if k == 'bin' then
    local op = expr.op
    if op == '+' or op == '-' or op == '*' then
      return finite_expr(expr.left, local_finite, global_finite, local_nonzero, global_nonzero) and
        finite_expr(expr.right, local_finite, global_finite, local_nonzero, global_nonzero)
    end
    if op == '/' or op == '%' then
      return finite_expr(expr.left, local_finite, global_finite, local_nonzero, global_nonzero) and
        finite_expr(expr.right, local_finite, global_finite, local_nonzero, global_nonzero) and
        emit_util.expr_is_nonzero(expr.right, local_nonzero, global_nonzero)
    end
    if op == '==' or op == '~=' or op == '<' or op == '>' or op == '<=' or op == '>=' or
        op == 'and' or op == 'or' then
      return true
    end
    return false
  end
  if k == 'call' then
    local name = expr.name
    local args = expr.args or {}
    if FINITE_CALLS[name] then return true end
    if name == 'mathop' and #args == 2 and args[1].k == 'lit' and
        type(args[1].value) == 'string' then
      local op = mathop_name(args[1])
      if op == 'atan' then return true end
      if op == 'abs' or op == 'floor' or op == 'ceiling' then
        return finite_expr(args[2], local_finite, global_finite, local_nonzero, global_nonzero)
      end
      if op == 'sin' or op == 'cos' then
        return finite_or_nan_expr(args[2], local_finite, global_finite, local_nonzero, global_nonzero)
      end
      if op == 'tan' then return false end
      if op == 'sqrt' then
        return finite_expr(args[2], local_finite, global_finite, local_nonzero, global_nonzero) and
          emit_util.expr_is_nonnegative(args[2])
      end
      if op == 'ln' or op == 'log' then
        return finite_expr(args[2], local_finite, global_finite, local_nonzero, global_nonzero) and
          emit_util.expr_is_positive(args[2])
      end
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
    if name == 'round' then
      return #args == 1 and finite_expr(args[1], local_finite, global_finite, local_nonzero, global_nonzero)
    end
    if name == 'to_number' or name == 'nan_zero' then
      return #args == 1 and finite_or_nan_expr(args[1], local_finite, global_finite, local_nonzero, global_nonzero)
    end
    if name == 'random' then
      return #args == 2 and
        finite_expr(args[1], local_finite, global_finite, local_nonzero, global_nonzero) and
        finite_expr(args[2], local_finite, global_finite, local_nonzero, global_nonzero)
    end
    if name == 'list_item' then
      return #args >= 1 and args[1].k == 'list' and
        emit_util.list_is_finite(args[1].owner, args[1].name)
    end
    if BOOLEAN_CALLS[name] then return true end
    if name == 'num' then
      return #args == 1 and finite_expr(args[1], local_finite, global_finite, local_nonzero, global_nonzero)
    end
    return false
  end
  if k == 'param' then return expr.ref ~= nil and expr.ref.finite == true end
  if k == 'listr' then return emit_util.list_is_finite(expr.list.owner, expr.list.name) end
  if k == 'index' then
    return type(expr.base) == 'table' and expr.base.k == 'list' and
      emit_util.list_is_finite(expr.base.owner, expr.base.name)
  end
  if k == 'coalesce' then
    return finite_expr(expr.left, local_finite, global_finite, local_nonzero, global_nonzero) and
      finite_expr(expr.right, local_finite, global_finite, local_nonzero, global_nonzero)
  end
  if k == 'un' then
    if expr.op == 'not' then return true end
    return finite_expr(expr.value, local_finite, global_finite, local_nonzero, global_nonzero)
  end
  if k == 'bool' then return true end
  if k == 'method' then
    return FINITE_METHODS[expr.name] == true
  end
  return false
end

finite_or_nan_expr = function(expr, local_finite, global_finite, local_nonzero, global_nonzero)
  if finite_expr(expr, local_finite, global_finite, local_nonzero, global_nonzero) then return true end
  if type(expr) ~= 'table' then return false end
  local k = expr.k
  if k == 'lit' then
    return type(expr.value) == 'number' and expr.value ~= expr.value
  end
  if k == 'call' and expr.name == 'mathop' and #(expr.args or {}) == 2 and
      expr.args[1].k == 'lit' and type(expr.args[1].value) == 'string' then
    local op = mathop_name(expr.args[1])
    if op == 'floor' or op == 'ceiling' or op == 'abs' then
      return finite_or_nan_expr(expr.args[2], local_finite, global_finite, local_nonzero, global_nonzero)
    end
    return op == 'sin' or op == 'cos' or op == 'asin' or
      op == 'acos' or op == 'atan'
  end
  if k == 'call' and expr.name == 'round' and #(expr.args or {}) == 1 then
    return finite_or_nan_expr(expr.args[1], local_finite, global_finite, local_nonzero, global_nonzero)
  end
  if k == 'bin' then
    local op = expr.op
    if op == '+' or op == '-' or op == '*' then
      return finite_or_nan_expr(expr.left, local_finite, global_finite, local_nonzero, global_nonzero) and
        finite_or_nan_expr(expr.right, local_finite, global_finite, local_nonzero, global_nonzero)
    end
    return false
  end
  if k == 'un' and expr.op == '-' then
    return finite_or_nan_expr(expr.value, local_finite, global_finite, local_nonzero, global_nonzero)
  end
  return false
end

emit_util.expr_is_finite = finite_expr

local expr_is_cast_safe
expr_is_cast_safe = function(expr, local_finite, global_finite, local_nonzero, global_nonzero)
  if type(expr) ~= 'table' then return false end
  if static_type(expr) == 'boolean' then return false end
  local k = expr.k
  if k == 'var' then
    local known
    if expr.owner == 'local' then
      known = emit_util.active_numeric_locals
    else
      known = emit_util.numeric_globals
    end
    if not (known ~= nil and known[expr.name] == true) then return false end
  elseif k == 'param' then
    if not (expr.ref ~= nil and expr.ref.numeric == true) then return false end
  elseif k == 'coalesce' then
    if not expr_is_cast_safe(expr.left, local_finite, global_finite,
        local_nonzero, global_nonzero) then
      return false
    end
    if not expr_is_cast_safe(expr.right, local_finite, global_finite,
        local_nonzero, global_nonzero) then
      return false
    end
  end
  return finite_expr(expr, local_finite, global_finite, local_nonzero, global_nonzero)
end
emit_util.expr_is_cast_safe = expr_is_cast_safe

local function same_repeatable(a, b)
  if type(a) ~= 'table' or type(b) ~= 'table' then return false end
  if not emit_util.expr_repeatable(a) then return false end
  return range_facts.range_expr_key(a) == range_facts.range_expr_key(b)
end

local function in_unit_range(expr, ctx)
  local value = constant_number(expr)
  if value ~= nil then
    return value == value and value >= -1 and value <= 1
  end
  local fact = range_fact(expr, ctx)
  if fact ~= nil and fact.lo ~= nil and fact.hi ~= nil then
    return fact.lo >= -1 and fact.hi <= 1
  end
  return false
end

-- Scratch's Cast.toNumber maps a NaN result to 0 at every operator input.
-- Expressions that can never produce NaN need no coercion; everything whose
-- result can be NaN (division/modulo, non-finite mathop, nested runtime
-- arithmetic) is wrapped in to_number at the operator boundary.
local EMPTY = {}
local expr_is_finite = emit_util.expr_is_finite
local nan_free_cache = setmetatable({}, { __mode = 'k' })
local nan_free_range = setmetatable({}, { __mode = 'k' })
local function finite_of(e, local_finite, global_finite, local_nonzero, global_nonzero, ctx)
  if range_is_finite(e, ctx) then return true end
  return expr_is_finite(e, local_finite, global_finite, local_nonzero, global_nonzero)
end
local function nan_free_impl(expr, local_finite, global_finite, local_nonzero, global_nonzero, ctx, cache_range)
  if type(expr) ~= 'table' then return true end
  local k = expr.k
  local cacheable = cache_range ~= nil and
    (k == 'bin' or k == 'call' or k == 'coalesce' or k == 'listr')
  if cacheable and nan_free_range[expr] == cache_range then
    return nan_free_cache[expr]
  end
  local result
  if k == 'lit' then
    result = type(expr.value) ~= 'number' or expr.value == expr.value
  elseif k == 'hex' or k == 'var' or k == 'prop' or k == 'len' then
    result = true
  elseif k == 'param' then
    result = expr.ref ~= nil and (expr.ref.finite == true or expr.ref.nan_free == true or
      expr.ref.hoist_name ~= nil)
  elseif k == 'listr' then
    if range_facts.read_is_number(expr, ctx) then
      result = true
    else
      local owner, name = expr.list.owner, expr.list.name
      result = emit_util.list_is_finite(owner, name) or emit_util.list_is_nan_free(owner, name)
    end
  elseif k == 'index' then
    if type(expr.base) == 'table' and expr.base.k == 'list' then
      local owner, name = expr.base.owner, expr.base.name
      result = emit_util.list_is_finite(owner, name) or emit_util.list_is_nan_free(owner, name)
    else
      result = false
    end
  elseif k == 'coalesce' then
    result = nan_free_impl(expr.left, local_finite, global_finite, local_nonzero, global_nonzero, ctx, cache_range) and
      nan_free_impl(expr.right, local_finite, global_finite, local_nonzero, global_nonzero, ctx, cache_range)
  elseif k == 'bin' then
    local op = expr.op
    if op == '+' then
      if emit_util.expr_is_nonnegative(expr.left, ctx) and emit_util.expr_is_nonnegative(expr.right, ctx) then
        result = true
      elseif finite_of(expr.left, local_finite, global_finite, local_nonzero, global_nonzero, ctx) or
          finite_of(expr.right, local_finite, global_finite, local_nonzero, global_nonzero, ctx) then
        result = true
      elseif finite_or_nan_expr(expr.left, local_finite, global_finite, local_nonzero, global_nonzero) and
          finite_or_nan_expr(expr.right, local_finite, global_finite, local_nonzero, global_nonzero) then
        result = true
      else
        result = same_repeatable(expr.left, expr.right) and
          nan_free_impl(expr.left, local_finite, global_finite, local_nonzero, global_nonzero, ctx, cache_range) and
          nan_free_impl(expr.right, local_finite, global_finite, local_nonzero, global_nonzero, ctx, cache_range)
      end
    elseif op == '-' then
      if finite_or_nan_expr(expr.left, local_finite, global_finite, local_nonzero, global_nonzero) and
          finite_or_nan_expr(expr.right, local_finite, global_finite, local_nonzero, global_nonzero) then
        result = true
      else
        result = finite_of(expr.left, local_finite, global_finite, local_nonzero, global_nonzero, ctx) or
          finite_of(expr.right, local_finite, global_finite, local_nonzero, global_nonzero, ctx)
      end
    elseif op == '*' then
      local left_finite = finite_of(expr.left, local_finite, global_finite, local_nonzero, global_nonzero, ctx)
      local right_finite = finite_of(expr.right, local_finite, global_finite, local_nonzero, global_nonzero, ctx)
      if left_finite and right_finite then
        result = true
      elseif (left_finite and emit_util.expr_is_nonzero(expr.left, local_nonzero, global_nonzero, ctx)) or
          (right_finite and emit_util.expr_is_nonzero(expr.right, local_nonzero, global_nonzero, ctx)) then
        result = true
      else
        result = same_repeatable(expr.left, expr.right) and
          nan_free_impl(expr.left, local_finite, global_finite, local_nonzero, global_nonzero, ctx, cache_range) and
          nan_free_impl(expr.right, local_finite, global_finite, local_nonzero, global_nonzero, ctx, cache_range)
      end
    elseif op == '/' then
      local left_finite = finite_of(expr.left, local_finite, global_finite, local_nonzero, global_nonzero, ctx)
      local right_finite = finite_of(expr.right, local_finite, global_finite, local_nonzero, global_nonzero, ctx)
      result = (left_finite and emit_util.expr_is_nonzero(expr.left, local_nonzero, global_nonzero, ctx)) or
        (right_finite and emit_util.expr_is_nonzero(expr.right, local_nonzero, global_nonzero, ctx))
    elseif op == '%' then
      local left_finite = finite_of(expr.left, local_finite, global_finite, local_nonzero, global_nonzero, ctx)
      local right_finite = finite_of(expr.right, local_finite, global_finite, local_nonzero, global_nonzero, ctx)
      result = left_finite and right_finite and
        emit_util.expr_is_nonzero(expr.right, local_nonzero, global_nonzero, ctx)
    else
      result = true
    end
  elseif k == 'call' then
    local name = expr.name
    local args = expr.args or {}
    if NAN_FREE_CALLS[name] then
      result = true
    elseif name == 'random' and #args == 2 then
      result = finite_of(args[1], local_finite, global_finite, local_nonzero, global_nonzero, ctx) and
        finite_of(args[2], local_finite, global_finite, local_nonzero, global_nonzero, ctx)
    elseif name == 'mathop' and #args == 2 and
        args[1].k == 'lit' and type(args[1].value) == 'string' then
      local op = mathop_name(args[1])
      if op == 'abs' or op == 'floor' or op == 'ceiling' or op == 'atan' or
          op == 'e ^' or op == '10 ^' then
        result = true
      elseif op == 'sin' or op == 'cos' or op == 'tan' then
        result = finite_of(args[2], local_finite, global_finite, local_nonzero, global_nonzero, ctx)
      elseif op == 'sqrt' or op == 'ln' or op == 'log' then
        result = emit_util.expr_is_nonnegative(args[2], ctx)
      elseif op == 'asin' or op == 'acos' then
        result = in_unit_range(args[2], ctx)
      else
        result = false
      end
    elseif name == 'list_item' then
      if #args >= 1 and type(args[1]) == 'table' and args[1].k == 'list' then
        result = emit_util.list_is_finite(args[1].owner, args[1].name)
      else
        result = false
      end
    elseif NUMERIC_CALLS[name] then
      result = false
    else
      result = true
    end
  elseif k == 'method' then
    if expr.name == 'of' then
      result = types.of_nan_free(expr)
    else
      result = not NUMERIC_METHODS[expr.name]
    end
  else
    result = true
  end
  if cacheable then
    nan_free_range[expr] = cache_range
    nan_free_cache[expr] = result
  end
  return result
end
local function expr_is_nan_free(expr, local_finite, global_finite, local_nonzero, global_nonzero, ctx)
  if type(expr) ~= 'table' then return true end
  local cache_range = nil
  if ctx ~= nil and ctx.range ~= nil and local_finite == nil and global_finite == nil and
      local_nonzero == nil and global_nonzero == nil then
    cache_range = ctx.range
  end
  local_finite = local_finite or emit_util.active_finite_locals or EMPTY
  global_finite = global_finite or emit_util.finite_globals or EMPTY
  local_nonzero = local_nonzero or emit_util.active_nonzero_locals or EMPTY
  global_nonzero = global_nonzero or emit_util.nonzero_globals or EMPTY
  return nan_free_impl(expr, local_finite, global_finite, local_nonzero, global_nonzero, ctx, cache_range)
end

emit_util.expr_is_nan_free = expr_is_nan_free

-- A numeric list is NaN-free when no write can store a NaN.  Infinity is
-- allowed: to_number leaves it unchanged, so only NaN needs the coercion.
function emit_util.compute_nan_free_lists(state)
  local targets = state.targets
  local finite_globals = state.finite_globals
  local finite_locals = state.finite_locals
  local nonzero_globals = state.nonzero_globals
  local nonzero_locals = state.nonzero_locals
  local init_finite = state.list_init_finite or {}
  local nan_free_global, nan_free_local = {}, {}
  for _, target in ipairs(targets) do nan_free_local[target.name] = {} end
  for name in pairs(state.numeric_global_lists or {}) do
    if init_finite['global\1' .. name] ~= 'nonfinite' then nan_free_global[name] = true end
  end
  for tname, bucket in pairs(state.numeric_local_lists or {}) do
    for name in pairs(bucket) do
      if init_finite[tname .. '\1' .. name] ~= 'nonfinite' then
        nan_free_local[tname][name] = true
      end
    end
  end
  local function list_nan_free(owner, name, tname)
    if owner == 'global' then return nan_free_global[name] == true end
    local bucket = nan_free_local[tname]
    return bucket ~= nil and bucket[name] == true
  end
  local function value_nan_free(expr, tname)
    if type(expr) ~= 'table' then return true end
    local k = expr.k
    if k == 'var' then
      if expr.owner == 'local' then
        local bucket = S.CLASS.nan_free and S.CLASS.nan_free[tname]
        return bucket ~= nil and bucket[expr.name] == true
      end
      local globals = S.CLASS.global_nan_free
      return globals ~= nil and globals[expr.name] == true
    elseif k == 'listr' then
      return list_nan_free(expr.list.owner, expr.list.name, tname)
    elseif k == 'index' then
      if type(expr.base) == 'table' and expr.base.k == 'list' then
        return list_nan_free(expr.base.owner, expr.base.name, tname)
      end
      return false
    elseif k == 'un' and expr.op == '-' then
      return value_nan_free(expr.value, tname)
    elseif k == 'coalesce' then
      return value_nan_free(expr.left, tname) and value_nan_free(expr.right, tname)
    elseif k == 'call' and expr.name == 'list_item' then
      local args = expr.args or {}
      if #args >= 1 and type(args[1]) == 'table' and args[1].k == 'list' then
        return list_nan_free(args[1].owner, args[1].name, tname)
      end
      return false
    end
    return emit_util.expr_is_nan_free(expr, finite_locals[tname] or {}, finite_globals,
      nonzero_locals[tname] or {}, nonzero_globals)
  end
  local changed = true
  while changed do
    changed = false
    for _, target in ipairs(targets) do
      local tname = target.name
      emit_util.active_finite_lists = finite_locals[tname] or {}
      emit_util.active_nan_free_lists = nan_free_local[tname] or {}
      for name, entries in pairs((state.local_list_writes or {})[tname] or {}) do
        if nan_free_local[tname][name] then
          for _, entry in ipairs(entries) do
            if not value_nan_free(entry.expr, tname) then
              nan_free_local[tname][name] = nil; changed = true; break
            end
          end
        end
      end
    end
    for name, entries in pairs(state.global_list_writes or {}) do
      if nan_free_global[name] then
        for _, entry in ipairs(entries) do
          local tname = entry.target
          emit_util.active_finite_lists = finite_locals[tname] or {}
          emit_util.active_nan_free_lists = nan_free_local[tname] or {}
          if not value_nan_free(entry.expr, tname) then
            nan_free_global[name] = nil; changed = true; break
          end
        end
      end
    end
  end
  emit_util.active_nan_free_lists = {}
  return nan_free_global, nan_free_local
end

local function raw_var_available(expr, ctx)
  if expr.owner == 'global' then return true end
  if expr.owner ~= 'local' then return false end
  if ctx ~= nil then
    local entry = emit_util.cached_var(ctx, 'local', expr.name)
    if entry ~= nil then
      return not entry.numeric_only and not entry.shared
    end
    local promoted = emit_util.promoted_var(ctx, 'local', expr.name)
    if promoted ~= nil then return not promoted.shared end
  end
  return not (CLASS.active_no_raw and CLASS.active_no_raw[expr.name])
end

local function raw_numeric_operand(expr, ctx)
  if type(expr) ~= 'table' then return false end
  local k = expr.k
  if k == 'var' then
    if expr.owner == 'global' then
      return CLASS.global_number ~= nil and CLASS.global_number[expr.name] == true
    end
    if expr.owner == 'local' then
      return CLASS.active_number ~= nil and CLASS.active_number[expr.name] == true and
        raw_var_available(expr, ctx)
    end
    return false
  end
  if k == 'bin' or k == 'method' then return static_type(expr) == 'number' end
  if k == 'call' then return expr.name == 'mathop' and static_type(expr) == 'number' end
  return false
end
emit_util.raw_numeric_operand = raw_numeric_operand

-- Expressions with no PRNG advance are safe to drop or to move inside a
-- range check: Scratch evaluates a block's inputs even when the operation is
-- a no-op, but a pure input has no observable effect.
local function expr_without_random(expr)
  if type(expr) ~= 'table' then return true end
  local k = expr.k
  if k == 'call' then
    if expr.name == 'random' then return false end
    for _, arg in ipairs(expr.args or {}) do
      if not expr_without_random(arg) then return false end
    end
    return true
  elseif k == 'bin' or k == 'coalesce' then
    return expr_without_random(expr.left) and expr_without_random(expr.right)
  elseif k == 'un' or k == 'bool' or k == 'len' then
    return expr_without_random(expr.value)
  elseif k == 'index' then
    return expr_without_random(expr.base) and expr_without_random(expr.index)
  elseif k == 'listr' then
    return expr_without_random(expr.idx)
  elseif k == 'table' then
    for _, item in ipairs(expr.items or {}) do
      if not expr_without_random(item) then return false end
    end
    return true
  elseif k == 'method' or k == 'tcall' then
    for _, arg in ipairs(expr.args or {}) do
      if not expr_without_random(arg) then return false end
    end
    return true
  end
  return true
end
emit_util.expr_without_random = expr_without_random

return {}
