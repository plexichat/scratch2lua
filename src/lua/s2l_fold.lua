-- Constant folding (O3) for expressions.

local util = require("s2l_util")
local clean_number = util.clean_number
local scratch_round = util.scratch_round
local scratch_string = util.scratch_string
local truthy = util.truthy
local ast = require("s2l_ast")
local bin = ast.bin
local bool = ast.bool
local call = ast.call
local index = ast.index
local len = ast.len
local lit = ast.lit
local method = ast.method
local table_expr = ast.table_expr
local tcall = ast.tcall
local un = ast.un

local M = {}

-- -- constant folding (O3) --------------------------------------------------

local function fold_binary(op, left, right)
  if left.k ~= 'lit' or right.k ~= 'lit' then return nil end
  local a, b = left.value, right.value
  if op == '+' or op == '-' or op == '*' or op == '/' or op == '%' then
    if type(a) ~= 'number' or type(b) ~= 'number' then return nil end
    if (op == '/' or op == '%') and b == 0 then return nil end
    local value
    if op == '+' then value = a + b
    elseif op == '-' then value = a - b
    elseif op == '*' then value = a * b
    elseif op == '/' then value = a / b
    else value = a - math.floor(a / b) * b end
    return lit(clean_number(value))
  end
  if op == '<' or op == '>' or op == '==' then
    if type(a) ~= 'number' or type(b) ~= 'number' then return nil end
    if op == '<' then return lit(a < b) end
    if op == '>' then return lit(a > b) end
    return lit(a == b)
  end
  if op == '..' then
    if (type(a) == 'string' or type(a) == 'number') and
        (type(b) == 'string' or type(b) == 'number') then
      return lit(scratch_string(a) .. scratch_string(b))
    end
    return nil
  end
  if op == 'and' or op == 'or' then
    if type(a) == 'boolean' and type(b) == 'boolean' then
      if op == 'and' then return lit(a and b) end
      return lit(a or b)
    end
  end
  return nil
end

local function fold_mathop(operator, value)
  if type(value) ~= 'number' then return nil end
  local result
  if operator == 'abs' then result = math.abs(value)
  elseif operator == 'floor' then result = math.floor(value)
  elseif operator == 'ceiling' then result = math.ceil(value)
  elseif operator == 'sqrt' then
    if value < 0 then return nil end
    result = math.sqrt(value)
  elseif operator == 'sin' then result = math.sin(value * math.pi / 180)
  elseif operator == 'cos' then result = math.cos(value * math.pi / 180)
  elseif operator == 'tan' then result = math.tan(value * math.pi / 180)
  elseif operator == 'asin' then
    if value < -1 or value > 1 then return nil end
    result = math.asin(value) * 180 / math.pi
  elseif operator == 'acos' then
    if value < -1 or value > 1 then return nil end
    result = math.acos(value) * 180 / math.pi
  elseif operator == 'atan' then result = math.atan(value) * 180 / math.pi
  elseif operator == 'ln' then
    if value <= 0 then return nil end
    result = math.log(value)
  elseif operator == 'log' then
    if value <= 0 then return nil end
    result = math.log(value, 10)
  elseif operator == 'e ^' then result = math.exp(value)
  elseif operator == '10 ^' then result = 10 ^ value
  else return nil end
  if result ~= result or result == math.huge or result == -math.huge then return nil end
  return clean_number(result)
end

local function fold_call(name, args)
  if name == 'round' and #args == 1 and args[1].k == 'lit' and type(args[1].value) == 'number' then
    return lit(scratch_round(args[1].value))
  end
  if name == 'length' and #args == 1 and args[1].k == 'lit' and type(args[1].value) == 'string' then
    return lit(#args[1].value)
  end
  if name == 'letter_of' and #args == 2 and args[1].k == 'lit' and args[2].k == 'lit' then
    local idx, text = args[1].value, args[2].value
    if type(idx) == 'number' and type(text) == 'string' then
      local position = math.floor(idx)
      if position >= 1 and position <= #text then return lit(string.sub(text, position, position)) end
      return lit('')
    end
  end
  if name == 'join' and #args == 2 and args[1].k == 'lit' and args[2].k == 'lit' then
    local a, b = args[1].value, args[2].value
    if (type(a) == 'string' or type(a) == 'number') and
        (type(b) == 'string' or type(b) == 'number') then
      return lit(scratch_string(a) .. scratch_string(b))
    end
  end
  if name == 'mathop' and #args == 2 and args[1].k == 'lit' and args[2].k == 'lit' and
      type(args[1].value) == 'string' then
    local value = fold_mathop(args[1].value, args[2].value)
    if value ~= nil then return lit(value) end
  end
  if name == 'bool' and #args == 1 and args[1].k == 'lit' then
    return lit(truthy(args[1].value))
  end
  return nil
end

local function fold_expr(expr)
  if type(expr) ~= 'table' then return expr end
  local k = expr.k
  if k == 'bin' then
    local left = fold_expr(expr.left)
    local right = fold_expr(expr.right)
    local folded = fold_binary(expr.op, left, right)
    if folded then return folded end
    return bin(expr.op, left, right)
  end
  if k == 'un' then
    local value = fold_expr(expr.value)
    if expr.op == 'not' and value.k == 'lit' and type(value.value) == 'boolean' then
      return lit(not value.value)
    end
    return un(expr.op, value)
  end
  if k == 'bool' then
    local value = fold_expr(expr.value)
    if value.k == 'lit' then return lit(truthy(value.value)) end
    return bool(value)
  end
  if k == 'call' then
    local args = {}
    for _, arg in ipairs(expr.args) do args[#args + 1] = fold_expr(arg) end
    local folded = fold_call(expr.name, args)
    if folded then return folded end
    return call(expr.name, args)
  end
  if k == 'method' then
    local args = {}
    for _, arg in ipairs(expr.args) do args[#args + 1] = fold_expr(arg) end
    return method(expr.name, args)
  end
  if k == 'tcall' then
    local args = {}
    for _, arg in ipairs(expr.args) do args[#args + 1] = fold_expr(arg) end
    return tcall(expr.name, args)
  end
  if k == 'index' then return index(fold_expr(expr.base), fold_expr(expr.index)) end
  if k == 'len' then
    local value = fold_expr(expr.value)
    if value.k == 'table' then return lit(#value.items) end
    if value.k == 'lit' and type(value.value) == 'string' then return lit(#value.value) end
    return len(value)
  end
  if k == 'table' then
    local items = {}
    for _, item in ipairs(expr.items) do items[#items + 1] = fold_expr(item) end
    return table_expr(items)
  end
  return expr
end

M.fold_expr = fold_expr

return M
