-- String, integer-shape and repeatability predicates shared by the emitter
-- and classifier.

local S = require("s2l_state")
local emit_util = S.emit_util
local types = require("s2l_types")
local static_type = types.static_type
local constant_number = types.constant_number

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
    local known = (expr.owner == 'local') and (emit_util.active_nonnum_string_locals or {}) or
      (emit_util.nonnum_string_globals or {})
    return known ~= nil and known[expr.name] == true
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
  return false
end

emit_util.expr_is_non_numeric_string = expr_is_non_numeric_string

local function expr_is_string(expr, ctx)
  if static_type(expr) == 'string' then return true end
  if type(expr) ~= 'table' then return false end
  local k = expr.k
  if k == 'var' then
    if expr.owner == 'luavar' then return expr.string_value == true end
    local known = (expr.owner == 'local') and (emit_util.active_string_locals or {}) or
      (emit_util.string_globals or {})
    if known ~= nil and known[expr.name] == true then return true end
    local nonnum = (expr.owner == 'local') and (emit_util.active_nonnum_string_locals or {}) or
      (emit_util.nonnum_string_globals or {})
    return nonnum ~= nil and nonnum[expr.name] == true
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
  if k == 'bin' then
    return expr.op == '..'
  end
  if k == 'call' then
    local name = expr.name
    if name == 'to_string' or name == 'join' or name == 'letter_of' or
        name == 'list_contents' or name == 'answer' or name == 'username' then
      return true
    end
    if name == 'list_item' and #(expr.args or {}) >= 1 then
      local list_arg = expr.args[1]
      return type(list_arg) == 'table' and list_arg.k == 'list' and
        emit_util.list_is_string ~= nil and
        emit_util.list_is_string(list_arg.owner, list_arg.name) == true
    end
    return false
  end
  if k == 'method' then
    if expr.name == 'of' then
      local kind = static_type(expr)
      return kind == 'string'
    end
    return expr.name == 'answer' or expr.name == 'username' or
      expr.name == 'costume_name' or expr.name == 'backdrop_name'
  end
  if k == 'prop' then
    return expr.name == 'costume_name' or expr.name == 'backdrop_name'
  end
  if k == 'tcall' then
    return expr.name == 'concat'
  end
  return false
end

emit_util.expr_is_string = expr_is_string

function emit_util.var_is_string(owner, name)
  if owner == 'local' then
    return (emit_util.active_string_locals or {})[name] == true or
      (emit_util.active_nonnum_string_locals or {})[name] == true
  end
  return (emit_util.string_globals or {})[name] == true or
    (emit_util.nonnum_string_globals or {})[name] == true
end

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
    if name == 'length' or name == 'list_length' or name == 'list_index_of' or
        name == 'round' then
      return true
    end
    if name == 'mathop' and #(expr.args or {}) == 2 and
        expr.args[1].k == 'lit' and type(expr.args[1].value) == 'string' then
      local op = string.lower(string.match(expr.args[1].value, '^%s*(.-)%s*$') or '')
      if op == 'floor' or op == 'ceiling' or op == 'round' then return true end
      if op == 'abs' then return expr_is_integer(expr.args[2]) end
    end
  end
  return false
end

emit_util.expr_is_integer = expr_is_integer

function emit_util.expr_repeatable(expr)
  if type(expr) ~= 'table' then return true end
  local k = expr.k
  if k == 'lit' or k == 'hex' or k == 'var' or k == 'list' or k == 'prop' or k == 'param' then
    return true
  end
  if k == 'bin' or k == 'coalesce' then
    return emit_util.expr_repeatable(expr.left) and emit_util.expr_repeatable(expr.right)
  end
  if k == 'un' or k == 'bool' or k == 'len' then return emit_util.expr_repeatable(expr.value) end
  if k == 'listr' then return emit_util.expr_repeatable(expr.idx) end
  if k == 'index' then
    return emit_util.expr_repeatable(expr.base) and emit_util.expr_repeatable(expr.index)
  end
  if k == 'call' or k == 'tcall' then
    local name = expr.name
    if name == 'random' or name == 'timer' or name == 'current' or
        name == 'days_since_2000' or name == 'mouse_x' or name == 'mouse_y' or
        name == 'loudness' then
      return false
    end
    for _, arg in ipairs(expr.args or {}) do
      if not emit_util.expr_repeatable(arg) then return false end
    end
    return true
  end
  return false
end

return {}
