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
  distance_to = true,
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
CLASS.may_be_nan = function(expr)
  if type(expr) ~= 'table' then return false end
  if expr.k == 'bin' then
    local op = expr.op
    if op == '/' or op == '%' then return true end
    return CLASS.may_be_nan(expr.left) or CLASS.may_be_nan(expr.right)
  end
  if expr.k == 'method' then
    if expr.name == 'mathop' then
      local argument = expr.args and expr.args[1]
      local text = type(argument) == 'table' and argument.k == 'lit' and argument.value
      if type(text) == 'string' then
        text = string.lower(text)
        if text == 'tan' or text == 'asin' or text == 'acos' or text == 'log'
            or text == 'ln' or text == 'sqrt' then
          return true
        end
      end
    end
    for _, arg in ipairs(expr.args or {}) do
      if CLASS.may_be_nan(arg) then return true end
    end
    return false
  end
  if expr.k == 'tcall' or expr.k == 'call' then
    for _, arg in ipairs(expr.args or {}) do
      if CLASS.may_be_nan(arg) then return true end
    end
    return false
  end
  if expr.k == 'un' or expr.k == 'len' or expr.k == 'index' then
    return CLASS.may_be_nan(expr.value or expr.base)
  end
  if expr.k == 'coalesce' then
    return CLASS.may_be_nan(expr.left) or CLASS.may_be_nan(expr.right)
  end
  return false
end

local function static_type(expr)
  if type(expr) ~= 'table' then return nil end
  local k = expr.k
  if k == 'lit' then
    local value = expr.value
    if type(value) == 'boolean' then return 'boolean' end
    if type(value) == 'number' then return 'number' end
    if type(value) == 'string' then return 'string' end
    return nil
  end
  if k == 'hex' then return 'number' end
  if k == 'prop' then
    if NUMERIC_PROPERTIES[expr.name] then return 'number' end
    if STRING_PROPERTIES[expr.name] then return 'string' end
    if BOOLEAN_PROPERTIES[expr.name] then return 'boolean' end
    return nil
  end
  if k == 'param' then
    if expr.ptype == 'boolean' then return 'boolean' end
    if expr.ref and expr.ref.numeric then return 'number' end
    return nil
  end
  if k == 'bool' then return 'boolean' end
  if k == 'len' then return 'number' end
  if k == 'listr' then
    if list_is_number(expr.list.owner, expr.list.name) then return 'number' end
    return nil
  end
  if k == 'tcall' then
    return expr.name == 'concat' and 'string' or nil
  end
  if k == 'bin' then
    local op = expr.op
    if op == '+' or op == '-' or op == '*' or op == '/' or op == '%' then return 'number' end
    if op == '==' or op == '~=' or op == '<' or op == '>' or op == '<=' or op == '>=' then return 'boolean' end
    if op == 'and' or op == 'or' then return 'boolean' end
    if op == '..' then return 'string' end
    return nil
  end
  if k == 'un' then
    return expr.op == 'not' and 'boolean' or nil
  end
  if k == 'call' then
    if NUMERIC_CALLS[expr.name] then return 'number' end
    if STRING_CALLS[expr.name] then return 'string' end
    if BOOLEAN_CALLS[expr.name] then return 'boolean' end
    return nil
  end
  if k == 'method' then
    if BOOLEAN_METHODS[expr.name] then return 'boolean' end
    if NUMERIC_METHODS[expr.name] then return 'number' end
    return nil
  end
  return nil
end

local function var_is_numeric(expr, ctx)
  local known = (expr.owner == 'local') and ctx.numeric_locals or ctx.numeric_globals
  return known ~= nil and known[expr.name] or false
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

local function cmp_class(expr, ctx)
  local kind = static_type(expr)
  if kind == 'number' then return 'num' end
  if kind == 'boolean' then return 'str' end
  if kind == 'string' then
    if type(expr) == 'table' and expr.k == 'lit' then
      return js_number(expr.value) ~= nil and 'num' or 'str'
    end
    return 'dyn'
  end
  if type(expr) == 'table' and expr.k == 'var' then
    return var_is_numeric(expr, ctx) and 'num' or 'dyn'
  end
  if type(expr) == 'table' and expr.k == 'param' then
    -- A custom block's declared parameter type is advisory: Scratch passes
    -- whatever the caller supplied, and projects rely on that (Mast 3D hands
    -- a 119 KB texture string to a parameter declared "number" and tests it
    -- against 0). Only a parameter whose every call site passes a number is
    -- numeric; the rest stay dynamic.
    if expr.ref and expr.ref.numeric then return 'num' end
    return 'dyn'
  end
  if type(expr) == 'table' and expr.k == 'method' then
    return NUMERIC_METHODS[expr.name] and 'num' or 'dyn'
  end
  return 'dyn'
end

-- Evaluate a literal-only arithmetic expression so the emitter can tell a
-- safe constant (2.5 + 0.5) from a runtime expression whose result may be NaN.
local function constant_number(expr)
  if type(expr) ~= 'table' then return nil end
  if expr.k == 'lit' then
    if type(expr.value) == 'number' then return expr.value end
    if type(expr.value) == 'string' then return js_number(expr.value) end
    return nil
  end
  if expr.k == 'hex' then return expr.value end
  if expr.k == 'bin' then
    local a = constant_number(expr.left)
    if a == nil then return nil end
    local b = constant_number(expr.right)
    if b == nil then return nil end
    local op = expr.op
    if op == '+' then return a + b end
    if op == '-' then return a - b end
    if op == '*' then return a * b end
    if op == '/' then return a / b end
    if op == '%' then
      if b == 0 then return 0 / 0 end
      return a - math.floor(a / b) * b
    end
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
M.num_form_is_number = num_form_is_number
M.cmp_class = cmp_class
M.constant_number = constant_number
M.var_is_numeric = var_is_numeric
M.NUMERIC_CALLS = NUMERIC_CALLS
M.BOOLEAN_CALLS = BOOLEAN_CALLS
M.NUMERIC_METHODS = NUMERIC_METHODS

return M
