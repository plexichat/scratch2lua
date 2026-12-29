-- Static type tables, NaN analysis, numeric form/comparison class/constant
-- number helpers, and integer literal/shape helpers.

local S = require("s2l_state")
local CLASS = S.CLASS
local emit_util = S.emit_util
local list_is_number = S.list_is_number
local list_is_numeric = S.list_is_numeric
local util = require("s2l_util")
local js_number = util.js_number

local M = {}

local NUMERIC_PROPERTIES = {
  x = true, y = true, direction = true, size = true, volume = true,
  costume_number = true, backdrop_number = true,
}
local STRING_PROPERTIES = { costume_name = true, backdrop_name = true }
local BOOLEAN_PROPERTIES = { visible = true }

local NUMERIC_CALLS = {
  add = true, sub = true, mul = true, div = true, mod = true,
  mouse_x = true, mouse_y = true, timer = true, loudness = true,
  current = true, days_since_2000 = true, random = true, round = true,
  mathop = true, length = true, list_length = true, list_index_of = true,
  distance_to = true, to_number = true,
}
local STRING_CALLS = { answer = true, username = true, letter_of = true, join = true,
  list_contents = true }
local BOOLEAN_CALLS = {
  key_pressed = true, mouse_down = true, contains = true, eq = true,
  not_eq = true, lt = true, gt = true, le = true, ge = true,
  list_contains = true, bool = true, and_ = true, or_ = true, not_ = true,
}
local BOOLEAN_METHODS = { touching = true, touching_color = true, color_touching_color = true }
local NUMERIC_METHODS = { distance_to = true }

-- Whether an expression can evaluate to NaN. A NaN only comes from an
-- operation that is undefined on real numbers, so a division, a modulo or one
-- of the maths functions that returns NaN outside its domain covers it; the
-- write path only has to normalise those.
CLASS.mathop_may_be_nan = function(expr)
  if (expr.k ~= 'call' and expr.k ~= 'method') or expr.name ~= 'mathop' then
    return false
  end
  local argument = expr.args and expr.args[1]
  local text = type(argument) == 'table' and argument.k == 'lit' and argument.value
  if type(text) ~= 'string' then return false end
  text = string.lower(string.match(text, '^%s*(.-)%s*$') or '')
  return text == 'tan' or text == 'asin' or text == 'acos' or text == 'log'
    or text == 'ln' or text == 'sqrt' or text == 'sin' or text == 'cos'
end

local function may_be_nan_raw(expr)
  if type(expr) ~= 'table' then return false end
  local k = expr.k
  if k == 'bin' then
    local op = expr.op
    if op == '/' or op == '%' then return true end
    return may_be_nan_raw(expr.left) or may_be_nan_raw(expr.right)
  end
  if k == 'param' then
    return expr.ref ~= nil and expr.ref.numeric == true and expr.ref.finite == false
  end
  if k == 'var' then
    if expr.owner == 'local' and CLASS.active_no_raw[expr.name] then return false end
    return not emit_util.expr_is_finite(expr, emit_util.active_finite_locals or {},
      emit_util.finite_globals or {}, emit_util.active_nonzero_locals or {},
      emit_util.nonzero_globals or {})
  end
  if k == 'listr' then
    if not (emit_util.list_is_finite(expr.list.owner, expr.list.name) or
        emit_util.list_is_nan_free(expr.list.owner, expr.list.name)) then
      return true
    end
    return may_be_nan_raw(expr.idx)
  end
  if k == 'index' then
    if type(expr.base) == 'table' and expr.base.k == 'list' and
        not (emit_util.list_is_finite(expr.base.owner, expr.base.name) or
          emit_util.list_is_nan_free(expr.base.owner, expr.base.name)) then
      return true
    end
    return may_be_nan_raw(expr.base) or may_be_nan_raw(expr.index)
  end
  if k == 'method' or k == 'tcall' or k == 'call' then
    if CLASS.mathop_may_be_nan(expr) then return true end
    if k == 'call' and expr.name == 'mathop' and #(expr.args or {}) == 2 then
      local arg = expr.args[1]
      local text = type(arg) == 'table' and arg.k == 'lit' and arg.value
      if type(text) == 'string' then
        text = string.lower(string.match(text, '^%s*(.-)%s*$') or '')
        if text == 'abs' or text == 'floor' or text == 'ceiling' or
            text == 'atan' or text == 'e ^' or text == '10 ^' then
          return false
        end
      end
    end
    if k == 'call' and (expr.name == 'to_number' or expr.name == 'length' or
        expr.name == 'list_length' or expr.name == 'list_index_of' or
        expr.name == 'round' or expr.name == 'mouse_x' or expr.name == 'mouse_y' or
        expr.name == 'timer' or expr.name == 'loudness' or expr.name == 'current' or
        expr.name == 'days_since_2000') then
      return false
    end
    if k == 'call' and expr.name == 'list_item' and #(expr.args or {}) >= 1 then
      local list_arg = expr.args[1]
      if type(list_arg) == 'table' and list_arg.k == 'list' and
          not (emit_util.list_is_finite(list_arg.owner, list_arg.name) or
            emit_util.list_is_nan_free(list_arg.owner, list_arg.name)) then
        return true
      end
    end
    if k == 'call' and expr.name == 'random' then
      local local_finite = emit_util.active_finite_locals or {}
      local global_finite = emit_util.finite_globals or {}
      local local_nonzero = emit_util.active_nonzero_locals or {}
      local global_nonzero = emit_util.nonzero_globals or {}
      for _, arg in ipairs(expr.args or {}) do
        if not emit_util.expr_is_finite(arg, local_finite, global_finite,
            local_nonzero, global_nonzero) then
          return true
        end
      end
      return false
    end
    for _, arg in ipairs(expr.args or {}) do
      if may_be_nan_raw(arg) then return true end
    end
    return false
  end
  if k == 'un' or k == 'len' then
    return may_be_nan_raw(expr.value)
  end
  if k == 'coalesce' then
    return may_be_nan_raw(expr.left) or may_be_nan_raw(expr.right)
  end
  return false
end

CLASS.may_be_nan = function(expr)
  if type(expr) ~= 'table' then return false end
  if expr.k == 'var' then
    if expr.owner == 'local' and CLASS.active_no_raw[expr.name] then return false end
    return not emit_util.expr_is_finite(expr, emit_util.active_finite_locals or {},
      emit_util.finite_globals or {}, emit_util.active_nonzero_locals or {},
      emit_util.nonzero_globals or {})
  end
  if emit_util.expr_is_nan_free ~= nil and emit_util.expr_is_nan_free(expr) then
    return false
  end
  return may_be_nan_raw(expr)
end

local function literal_text(expr)
  if type(expr) == 'table' and expr.k == 'lit' and type(expr.value) == 'string' then
    return expr.value
  end
  return nil
end

local OF_NUMERIC_ANY = { volume = true }
local OF_NUMERIC_SPRITE = {
  ['x position'] = true, ['y position'] = true, direction = true,
  ['costume #'] = true, size = true,
}
local OF_NUMERIC_STAGE = { ['background #'] = true, ['backdrop #'] = true }
local OF_STRING_STAGE = { ['backdrop name'] = true }
local OF_STRING_SPRITE = { ['costume name'] = true }

local function of_static_type(expr)
  local args = expr.args or {}
  local property = literal_text(args[1])
  if property == nil then return nil end
  if OF_NUMERIC_ANY[property] then return 'number' end
  local object = literal_text(args[2])
  if object == '_stage_' then
    if OF_NUMERIC_STAGE[property] then return 'number' end
    if OF_STRING_STAGE[property] then return 'string' end
    local globals = emit_util.string_globals
    if globals ~= nil and globals[property] == true then return 'string' end
    return nil
  end
  if object ~= nil then
    if OF_NUMERIC_SPRITE[property] then return 'number' end
    if OF_STRING_SPRITE[property] then return 'string' end
    local locals = emit_util.string_locals
    if locals ~= nil and locals[object] ~= nil and locals[object][property] == true then
      return 'string'
    end
  end
  return nil
end

local function of_is_number(expr)
  local args = expr.args or {}
  local property = literal_text(args[1])
  if property == nil then return false end
  if OF_NUMERIC_ANY[property] then return true end
  local object = literal_text(args[2])
  if object == '_stage_' then
    if OF_NUMERIC_STAGE[property] then return true end
    local numbers = CLASS.global_number
    return numbers ~= nil and numbers[property] == true
  end
  if object ~= nil then
    if OF_NUMERIC_SPRITE[property] then return true end
    local numbers = CLASS.number and CLASS.number[object]
    return numbers ~= nil and numbers[property] == true
  end
  return false
end

local function of_nan_free(expr)
  local args = expr.args or {}
  local property = literal_text(args[1])
  if property == nil then return false end
  if OF_NUMERIC_ANY[property] then return true end
  local object = literal_text(args[2])
  if object == '_stage_' then
    if OF_NUMERIC_STAGE[property] or OF_STRING_STAGE[property] then return true end
    local nan_free = CLASS.global_nan_free
    return nan_free ~= nil and nan_free[property] == true
  end
  if object ~= nil then
    if OF_NUMERIC_SPRITE[property] or OF_STRING_SPRITE[property] then return true end
    local bucket = CLASS.nan_free and CLASS.nan_free[object]
    return bucket ~= nil and bucket[property] == true
  end
  return false
end

local function static_type(expr)
  if type(expr) ~= 'table' then return nil end
  local k = expr.k
  if k == 'var' or k == 'list' or k == 'coalesce' or k == 'index' or k == 'table' or
      k == 'unsupported' then return nil end
  if k == 'lit' then
    local value = expr.value
    local vt = type(value)
    if vt == 'string' then return 'string' end
    if vt == 'number' then return 'number' end
    if vt == 'boolean' then return 'boolean' end
    return nil
  end
  if k == 'bin' then
    local op = expr.op
    if op == '+' or op == '-' or op == '*' or op == '/' or op == '%' then return 'number' end
    if op == '==' or op == '~=' or op == '<' or op == '>' or op == '<=' or op == '>=' then
      return 'boolean'
    end
    if op == 'and' or op == 'or' then return 'boolean' end
    if op == '..' then return 'string' end
    return nil
  end
  if k == 'call' then
    local name = expr.name
    if name == 'num' or NUMERIC_CALLS[name] then return 'number' end
    if STRING_CALLS[name] then return 'string' end
    if BOOLEAN_CALLS[name] then return 'boolean' end
    return nil
  end
  if k == 'hex' or k == 'len' then return 'number' end
  if k == 'bool' then return 'boolean' end
  if k == 'param' then
    if expr.ptype == 'boolean' then return 'boolean' end
    if expr.ref and expr.ref.numeric then return 'number' end
    return nil
  end
  if k == 'prop' then
    local name = expr.name
    if NUMERIC_PROPERTIES[name] then return 'number' end
    if STRING_PROPERTIES[name] then return 'string' end
    if BOOLEAN_PROPERTIES[name] then return 'boolean' end
    return nil
  end
  if k == 'listr' then
    if list_is_number(expr.list.owner, expr.list.name) then return 'number' end
    return nil
  end
  if k == 'method' then
    if expr.name == 'of' then
      local kind = of_static_type(expr)
      if kind ~= nil then return kind end
    end
    if BOOLEAN_METHODS[expr.name] then return 'boolean' end
    if NUMERIC_METHODS[expr.name] then return 'number' end
    return nil
  end
  if k == 'un' then
    return expr.op == 'not' and 'boolean' or nil
  end
  if k == 'tcall' then
    return expr.name == 'concat' and 'string' or nil
  end
  return nil
end

local function var_is_numeric(expr, ctx)
  local known
  if expr.owner == 'local' then known = ctx.numeric_locals else known = ctx.numeric_globals end
  return known ~= nil and known[expr.name] or false
end

local function var_is_strict_numeric(expr, ctx)
  local known
  if expr.owner == 'local' then
    known = S.CLASS.active_strict
    if known == nil then known = ctx.strict_locals or ctx.numeric_locals end
  else
    known = S.CLASS.global_strict
    if known == nil then known = ctx.strict_globals or ctx.numeric_globals end
  end
  return known ~= nil and known[expr.name] == true
end

local function num_form_is_number(expr)
  if type(expr) ~= 'table' then return false end
  if expr.k == 'var' then return true end
  if static_type(expr) == 'number' then return true end
  if expr.k == 'lit' and type(expr.value) == 'string' then return js_number(expr.value) ~= nil end
  if expr.k == 'param' then
    return (expr.ref ~= nil and (expr.ref.numeric or expr.ref.hoist_name ~= nil)) or
           expr.ptype == 'number'
  end
  if expr.k == 'method' then return NUMERIC_METHODS[expr.name] or false end
  if expr.k == 'listr' then return list_is_numeric(expr.list.owner, expr.list.name) end
  return false
end

local literal_cmp_cache = {}
local function literal_cmp_class(text)
  local cached = literal_cmp_cache[text]
  if cached ~= nil then return cached end
  local stripped = emit_util.trim(text)
  local class
  if stripped == '' then
    class = 'str'
  else
    local number = js_number(text)
    if number ~= nil then
      if number == number and number ~= math.huge and number ~= -math.huge then
        class = 'num'
      else
        class = 'dyn'
      end
    else
      local lower = string.lower(stripped)
      if lower == 'infinity' or lower == '+infinity' or lower == '-infinity' then
        class = 'dyn'
      elseif string.match(stripped, '^[+-]?0[xX][%da-fA-F]+$') or
          string.match(stripped, '^[+-]?0[bB][01]+$') or
          string.match(stripped, '^[+-]?0[oO][0-7]+$') then
        class = 'dyn'
      else
        class = 'str'
      end
    end
  end
  literal_cmp_cache[text] = class
  return class
end

local function cmp_class(expr, ctx, kind)
  kind = kind or static_type(expr)
  if kind == 'number' then return 'num' end
  if kind == 'boolean' then return 'str' end
  if kind == 'string' then
    if type(expr) == 'table' and expr.k == 'lit' then
      return literal_cmp_class(expr.value)
    end
    return 'dyn'
  end
  if type(expr) ~= 'table' then return 'dyn' end
  local k = expr.k
  if k == 'var' then
    return var_is_strict_numeric(expr, ctx) and 'num' or 'dyn'
  end
  if k == 'param' then
    -- A custom block's declared parameter type is advisory: Scratch passes
    -- whatever the caller supplied, and projects rely on that (Mast 3D hands
    -- a 119 KB texture string to a parameter declared "number" and tests it
    -- against 0). Only a parameter whose every call site passes a number is
    -- numeric; the rest stay dynamic.
    if expr.ref and expr.ref.numeric then return 'num' end
    return 'dyn'
  end
  if k == 'method' then
    return NUMERIC_METHODS[expr.name] and 'num' or 'dyn'
  end
  if k == 'listr' then
    local owner, name = expr.list.owner, expr.list.name
    if list_is_numeric(owner, name) or list_is_number(owner, name) then return 'num' end
    return 'dyn'
  end
  return 'dyn'
end

-- Evaluate a literal-only arithmetic expression so the emitter can tell a
-- safe constant (2.5 + 0.5) from a runtime expression whose result may be NaN.
local constant_number_cache = setmetatable({}, { __mode = 'k' })
local NO_CONSTANT = {}
local function constant_number(expr)
  if type(expr) ~= 'table' then return nil end
  local k = expr.k
  if k == 'lit' then
    local value = expr.value
    if type(value) == 'number' then return value end
    if type(value) == 'string' then
      local cached = constant_number_cache[expr]
      if cached ~= nil then
        if cached == NO_CONSTANT then return nil end
        return cached
      end
      local n = js_number(value)
      constant_number_cache[expr] = n == nil and NO_CONSTANT or n
      return n
    end
    return nil
  end
  if k == 'hex' then return expr.value end
  if k == 'bin' then
    local cached = constant_number_cache[expr]
    if cached ~= nil then
      if cached == NO_CONSTANT then return nil end
      return cached
    end
    local result
    local left = expr.left
    local lk = left.k
    if lk == 'lit' or lk == 'hex' or lk == 'bin' then
      local a = constant_number(left)
      if a ~= nil then
        local right = expr.right
        local rk = right.k
        if rk == 'lit' or rk == 'hex' or rk == 'bin' then
          local b = constant_number(right)
          if b ~= nil then
            local op = expr.op
            if op == '+' then result = a + b
            elseif op == '-' then result = a - b
            elseif op == '*' then result = a * b
            elseif op == '/' then result = a / b
            elseif op == '%' then
              if b == 0 then result = 0 / 0
              else
                result = math.fmod(a + 0.0, b + 0.0)
                if result / b < 0 then result = result + b end
              end
            end
          end
        end
      end
    end
    constant_number_cache[expr] = result == nil and NO_CONSTANT or result
    return result
  end
  return nil
end

-- An index that can only be a whole number: a positive integer, a variable
-- whose value Scratch keeps numeric, a whole-number reporter, or one of those
-- combined with integer constants.
function emit_util.integer_literal(expr)
  if type(expr) ~= 'table' or expr.k ~= 'lit' then return nil end
  local value = expr.value
  if type(value) == 'number' then
    if value == math.floor(value) then return value end
    return nil
  end
  if type(value) == 'string' then
    local number = js_number(value)
    if number ~= nil and number == math.floor(number) then return number end
  end
  return nil
end

function emit_util.integer_shaped(expr)
  if type(expr) ~= 'table' then return false end
  if expr.k == 'lit' then
    local value = emit_util.integer_literal(expr)
    return value ~= nil and value >= 1
  end
  if expr.k == 'var' then return true end
  if expr.k == 'len' then return true end
  if expr.k == 'call' then
    if expr.name == 'list_index_of' or expr.name == 'list_length' or
        expr.name == 'length' or expr.name == 'round' then
      return true
    end
    if expr.name == 'mathop' and #expr.args == 2 and
        expr.args[1].k == 'lit' and type(expr.args[1].value) == 'string' then
      local op = string.lower(string.match(expr.args[1].value, '^%s*(.-)%s*$') or '')
      if op == 'floor' or op == 'ceiling' then return true end
      if op == 'abs' and emit_util.integer_shaped(expr.args[2]) then return true end
    end
    return false
  end
  if expr.k == 'bin' and (expr.op == '+' or expr.op == '-' or expr.op == '*') then
    if emit_util.integer_shaped(expr.left) and emit_util.integer_shaped(expr.right) then return true end
    if emit_util.integer_shaped(expr.left) and emit_util.integer_literal(expr.right) ~= nil then return true end
    if emit_util.integer_shaped(expr.right) and emit_util.integer_literal(expr.left) ~= nil then return true end
  end
  return false
end

M.static_type = static_type
M.of_is_number = of_is_number
M.of_nan_free = of_nan_free
M.num_form_is_number = num_form_is_number
M.cmp_class = cmp_class
M.constant_number = constant_number
M.var_is_numeric = var_is_numeric
M.NUMERIC_CALLS = NUMERIC_CALLS
M.BOOLEAN_CALLS = BOOLEAN_CALLS
M.NUMERIC_METHODS = NUMERIC_METHODS

return M
